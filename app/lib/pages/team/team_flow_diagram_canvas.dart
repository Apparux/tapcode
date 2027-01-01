part of 'team_flow_diagram.dart';

/// 中央靠上對齊的縱向需求流程圖畫布：
/// - 絕不垂直置中，第一眼直接落在需求標題、起點與主流程；
/// - 支援單列節點、雙列並行分叉、3..10+ 項雙列等高分組網格（零水平溢出）、前序連續完成折疊帶、
///   已解決關卡膠囊、開放中的方案確認卡／返工決定卡、退回虛線環線、下一步虛線預告與已結束標記。
class _FlowDiagramCanvasPane extends StatelessWidget {
  const _FlowDiagramCanvasPane({
    required this.snapshot,
    required this.controller,
    this.teamSummary,
    required this.scrollController,
    this.openGateKey,
    required this.mobile,
    required this.dockRightColumn,
    required this.planCommentController,
    required this.leaderControlAvailable,
    this.onTakeLeaderControl,
    this.onControlDenied,
    this.selectedReworkCandidateId,
    required this.reworkPickerExpanded,
    required this.onToggleReworkPicker,
    required this.onPickReworkCandidate,
    this.utcOffsetMinutes,
    required this.onSelectNode,
    required this.onOpenFullPlanDoc,
    required this.onOpenNarrowSummary,
    this.onOpenVerify,
  });

  final FlowDiagramSnapshot snapshot;
  final TeamFlowDiagramController controller;
  final TeamSummary? teamSummary;
  final ScrollController scrollController;
  final Key? openGateKey;
  final bool mobile;
  final bool dockRightColumn;
  final TextEditingController planCommentController;
  final bool leaderControlAvailable;
  final VoidCallback? onTakeLeaderControl;
  final ValueChanged<ApiError>? onControlDenied;
  final String? selectedReworkCandidateId;
  final bool reworkPickerExpanded;
  final VoidCallback onToggleReworkPicker;
  final ValueChanged<String> onPickReworkCandidate;
  final int? utcOffsetMinutes;
  final void Function(String nodeId, String title) onSelectNode;
  final ValueChanged<String> onOpenFullPlanDoc;
  final VoidCallback onOpenNarrowSummary;
  final ValueChanged<String>? onOpenVerify;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final selected = snapshot.selected;
    if (selected == null) {
      return Center(
        child: Text('暂无选中的需求', style: TapText.sans(12.5, color: c.mutedFg)),
      );
    }

    final reqRow = snapshot.selectedRequirementRow;
    final blocks = projectFlowDiagramBlocks(
      selected,
      asOf: snapshot.asOf,
      prefixExpanded: controller.prefixExpanded,
      expandedChainRoots: controller.expandedChainRoots,
    );

    // 拆出尾端的預設步驟（`kind == 'step' && state == 'planned'`）統一收束在底部「下一步」虛線區，避免多個空白大框拉長頁面。
    final mainBlocks = <FlowDisplayBlock>[];
    final plannedSteps = <FlowDiagramNode>[];
    for (final b in blocks) {
      if (b is FlowRowBlock && b.cards.length == 1 && b.cards.single.primary.isPlannedStep) {
        plannedSteps.add(b.cards.single.primary);
      } else {
        mainBlocks.add(b);
      }
    }

    final padH = (mobile ? 10.0 : 18.0) * k;
    final colGap = (mobile ? 7.0 : 12.0) * k;

    // 需求存在開放關卡且關卡前已有已完成的方案／方案確認等前序步驟時，預設將「起點＋已完成前序方案與確認」收成單行摘要，
    // 確保需要使用者決定的關卡與三個按鈕在第一眼完整露出（點擊可展開）。
    final openGateBlockIdx = mainBlocks.indexWhere(
      (b) => b is FlowRowBlock && b.cards.any((card) => card.primary.isOpenWait),
    );
    var preCollapseCount = 0;
    if (openGateBlockIdx >= 2) {
      while (preCollapseCount < openGateBlockIdx) {
        final b = mainBlocks[preCollapseCount];
        if (b is FlowRowBlock &&
            b.cards.length == 1 &&
            (b.cards.single.primary.isCompletedCleanly || b.cards.single.primary.isResolvedWait)) {
          preCollapseCount++;
        } else {
          break;
        }
      }
    }
    final collapsePreGate = preCollapseCount > 0 && !controller.preGateExpanded;
    final collapsedPreCards = preCollapseCount > 0
        ? [for (var i = 0; i < preCollapseCount; i++) (mainBlocks[i] as FlowRowBlock).cards.single]
        : const <FlowProjectedCard>[];
    final startBlockIdx = collapsePreGate ? preCollapseCount : 0;

    bool isTwoColParallelBlock(FlowDisplayBlock b) => b is FlowRowBlock && b.cards.length == 2;
    double rightReturnInsetFor(FlowDisplayBlock b, {required bool twoCols}) {
      if (!twoCols || !isTwoColParallelBlock(b)) return 0.0;
      final rightCard = (b as FlowRowBlock).cards[1];
      final hasLoop = rightCard.trailingChainCards.any(
        (tc) => tc.primary.kind == 'review' && tc.primary.state == 'rework',
      );
      return hasLoop ? (mobile ? 11.0 : 12.0) * k : 0.0;
    }

    FlowDiagramNode lastBranchNode(FlowProjectedCard branch) =>
        branch.trailingChainCards.isNotEmpty ? branch.trailingChainCards.last.primary : branch.primary;

    Widget connectorAfterBlock(int idx, {required bool twoCols, bool toDashedHint = false}) {
      if (idx >= 0 && idx < mainBlocks.length && isTwoColParallelBlock(mainBlocks[idx])) {
        final cards = (mainBlocks[idx] as FlowRowBlock).cards;
        if (twoCols) {
          final leftDashed = toDashedHint || !lastBranchNode(cards[0]).isCompletedCleanly;
          final rightDashed = toDashedHint || !lastBranchNode(cards[1]).isCompletedCleanly;
          return _ParallelMergeArrow(
            colGap: colGap,
            rightInset: rightReturnInsetFor(mainBlocks[idx], twoCols: twoCols),
            leftDashed: leftDashed,
            rightDashed: rightDashed,
            compact: mobile,
          );
        }
      }
      return _VerticalFlowArrow(dashed: toDashedHint, compact: mobile);
    }

    // 前序連續完成收合帶（如場景 `d`）預設已把「起點」一併收進收合列，展開後才露出原話框。
    final hasFoldedPrefix = mainBlocks.isNotEmpty && mainBlocks.first is FlowFoldedPrefixBlock;

    // 單列相鄰卡片之間的退回關係（如場景 `e` 的 `edges` 含 `kind == 'return'`）。
    final singleColReturnLoops = <int, FlowReturnLoopAnnotation>{};
    for (var i = 0; i + 1 < mainBlocks.length; i++) {
      final b0 = mainBlocks[i];
      final b1 = mainBlocks[i + 1];
      if (b0 is FlowRowBlock && b0.cards.length == 1 && b1 is FlowRowBlock && b1.cards.length == 1) {
        if (b0.cards.single.primary.kind == 'wait' || b1.cards.single.primary.kind == 'wait') continue;
        final loop = matchSingleColumnReturnLoop(selected, b0.cards.single, b1.cards.single);
        if (loop != null) {
          singleColReturnLoops[i] = loop;
        }
      }
    }

    return SingleChildScrollView(
      key: PageStorageKey<String>('team-flow-canvas:${snapshot.teamId}:${selected.id}'),
      controller: scrollController,
      padding: EdgeInsets.fromLTRB(padH, (mobile ? 6 : (hasFoldedPrefix ? 10 : 12)) * k, padH, 24 * k),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 640 * k),
          child: LayoutBuilder(
            builder: (context, colBox) {
              final textScaler = MediaQuery.textScalerOf(context);
              final textScale = textScaler.scale(1.0).clamp(1.0, 3.0);
              final availW = colBox.maxWidth.isFinite ? colBox.maxWidth : (mobile ? 370 * k : 640 * k);
              final effectiveWidthCss = (availW / k) / textScale;
              // 手機 390 與 360 寬預設均啟用雙欄分支與右側退回虛線；僅在系統字體大幅放大（有效單欄寬過窄）時退回單欄但保留全部連線。
              final twoCols = !mobile || effectiveWidthCss >= 265.0;
              final useSideReturnLoop =
                  singleColReturnLoops.isNotEmpty &&
                  colBox.maxWidth.isFinite &&
                  (mobile ? effectiveWidthCss >= 265.0 : colBox.maxWidth >= 420 * k);
              final sideGutter = useSideReturnLoop ? (mobile ? 62.0 : 70.0) * k : 0.0;

              Widget padForSideLoop(Widget child) => sideGutter > 0
                  ? Padding(
                      padding: EdgeInsets.only(right: sideGutter),
                      child: child,
                    )
                  : child;

              // 手機端在無右側退回槽時將單列主幹節點略收於中央（與全寬雙欄分支形成清晰的「分叉→匯合」圖形輪廓）。
              Widget wrapMobileSingleTrunk(Widget child) {
                if (!mobile || sideGutter > 0 || !twoCols) return child;
                return Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: 304 * k),
                    child: child,
                  ),
                );
              }

              // 手機端「下一步」節點：單列主幹寬度放得下一行時維持居中主幹寬；放不下一行時改用整寬，整寬仍放不下才換行。
              Widget wrapMobileNextStep({
                required String badge,
                required String title,
                String? trailing,
                required Widget child,
              }) {
                if (!mobile || sideGutter > 0 || !twoCols) return child;
                final badgeTp = TextPainter(
                  text: TextSpan(
                    text: badge,
                    style: TapText.sans(10.8, weight: FontWeight.w600),
                  ),
                  textDirection: TextDirection.ltr,
                  textScaler: textScaler,
                )..layout();
                final trailingTp = trailing == null
                    ? null
                    : (TextPainter(
                        text: TextSpan(text: trailing, style: TapText.sans(11.2)),
                        textDirection: TextDirection.ltr,
                        textScaler: textScaler,
                      )..layout());
                final fixedChrome =
                    20.0 * k +
                    (badgeTp.width.ceilToDouble() + 12.0 * k) +
                    6.5 * k +
                    (trailingTp != null ? (6.5 * k + trailingTp.width.ceilToDouble()) : 0.0) +
                    2.0 * k;
                final trunkTitleMaxW = math.max(1.0, 304.0 * k - fixedChrome);
                final titleTp = TextPainter(
                  text: TextSpan(
                    text: title,
                    style: TapText.sans(11.8, weight: FontWeight.w600),
                  ),
                  textDirection: TextDirection.ltr,
                  textScaler: textScaler,
                  maxLines: 1,
                )..layout(maxWidth: trunkTitleMaxW);
                final fitsOneLineInTrunk = !titleTp.didExceedMaxLines;
                badgeTp.dispose();
                trailingTp?.dispose();
                titleTp.dispose();
                return fitsOneLineInTrunk ? wrapMobileSingleTrunk(child) : child;
              }

              final bodyChildren = <Widget>[
                _DemandFlowHeader(
                  snapshot: snapshot,
                  selected: selected,
                  reqRow: reqRow,
                  mobile: mobile,
                  showSummaryTrigger: !mobile && !dockRightColumn,
                  onOpenSummary: onOpenNarrowSummary,
                  utcOffsetMinutes: utcOffsetMinutes,
                ),
                SizedBox(height: (mobile ? 5 : ((collapsePreGate || hasFoldedPrefix) ? 8 : 11)) * k),
              ];

              if (collapsePreGate) {
                bodyChildren.add(
                  padForSideLoop(
                    _CollapsedOriginAndPlanBar(
                      snapshot: snapshot,
                      teamSummary: teamSummary,
                      cards: collapsedPreCards,
                      mobile: mobile,
                      utcOffsetMinutes: utcOffsetMinutes,
                      onExpand: controller.togglePreGateExpanded,
                    ),
                  ),
                );
              } else if (!hasFoldedPrefix) {
                if (preCollapseCount > 0) {
                  bodyChildren.add(
                    padForSideLoop(
                      Padding(
                        padding: EdgeInsets.only(bottom: 4 * k),
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: _InlineLinkButton(
                            key: const ValueKey('flow-pregate-collapse-btn'),
                            label: '收起起点与方案 ▴',
                            color: c.mutedFg,
                            onTap: controller.togglePreGateExpanded,
                          ),
                        ),
                      ),
                    ),
                  );
                }
                bodyChildren.add(
                  padForSideLoop(
                    mobile
                        ? _MobileOriginSmallNode(
                            selected: selected,
                            reqRow: reqRow,
                            utcOffsetMinutes: utcOffsetMinutes,
                            onTap: onOpenNarrowSummary,
                          )
                        : _OriginPromptBox(selected: selected, reqRow: reqRow, utcOffsetMinutes: utcOffsetMinutes),
                  ),
                );
              }

              var i = startBlockIdx;
              while (i < mainBlocks.length) {
                final curBlock = mainBlocks[i];
                final suppressLeadingArrow =
                    (i == startBlockIdx && hasFoldedPrefix) || (isTwoColParallelBlock(curBlock) && twoCols);

                if (!suppressLeadingArrow) {
                  if (i == startBlockIdx) {
                    bodyChildren.add(padForSideLoop(_VerticalFlowArrow(compact: mobile)));
                  } else {
                    final prevLoop = !useSideReturnLoop ? singleColReturnLoops[i - 1] : null;
                    if (prevLoop != null) {
                      bodyChildren.add(_InlineReturnConnectorArrow(annotation: prevLoop));
                    } else {
                      bodyChildren.add(
                        padForSideLoop(
                          hasFoldedPrefix && i == 1
                              ? const _VerticalFlowArrow(compact: true)
                              : connectorAfterBlock(i - 1, twoCols: twoCols),
                        ),
                      );
                    }
                  }
                }

                final sideLoop = useSideReturnLoop ? singleColReturnLoops[i] : null;
                if (sideLoop != null && i + 1 < mainBlocks.length) {
                  final upperWidget = _buildDisplayBlock(
                    context,
                    selected,
                    reqRow,
                    mainBlocks[i],
                    index: i,
                    twoCols: twoCols,
                    inSideLoop: true,
                    availColumnWidth: math.max(0.0, availW - sideGutter),
                  );
                  final lowerWidget = _buildDisplayBlock(
                    context,
                    selected,
                    reqRow,
                    mainBlocks[i + 1],
                    index: i + 1,
                    twoCols: twoCols,
                    inSideLoop: true,
                    availColumnWidth: math.max(0.0, availW - sideGutter),
                  );
                  bodyChildren.add(
                    _SideReturnLoopPair(
                      upper: upperWidget,
                      lower: lowerWidget,
                      annotation: sideLoop,
                      gutterWidth: sideGutter,
                      compact: mobile,
                    ),
                  );
                  i += 2;
                  continue;
                }

                final isSingleNonGate =
                    curBlock is FlowRowBlock && curBlock.cards.length == 1 && !curBlock.cards.single.primary.isOpenWait;
                final blockAvailW = math.max(0.0, availW - sideGutter);
                final effectiveCardW = (isSingleNonGate && mobile && sideGutter == 0 && twoCols)
                    ? math.min(blockAvailW, 304 * k)
                    : blockAvailW;
                final builtBlock = _buildDisplayBlock(
                  context,
                  selected,
                  reqRow,
                  curBlock,
                  index: i,
                  twoCols: twoCols,
                  inSideLoop: false,
                  availColumnWidth: effectiveCardW,
                );
                bodyChildren.add(padForSideLoop(isSingleNonGate ? wrapMobileSingleTrunk(builtBlock) : builtBlock));
                i++;
              }

              if (plannedSteps.isNotEmpty) {
                final plannedTitles = [for (final s in plannedSteps) s.title].join(' → ');
                final plannedBadge = plannedSteps.length > 1
                    ? '下一步 · 预设 ${plannedSteps.length} 项'
                    : '下一步 · ${flowStageLabel(plannedSteps.first.stage)}';
                bodyChildren.add(
                  padForSideLoop(connectorAfterBlock(mainBlocks.length - 1, twoCols: twoCols, toDashedHint: true)),
                );
                bodyChildren.add(
                  padForSideLoop(
                    wrapMobileNextStep(
                      badge: plannedBadge,
                      title: plannedTitles,
                      child: _PlannedStepsHintBox(steps: plannedSteps, compact: mobile),
                    ),
                  ),
                );
              } else if (selected.next != null) {
                final rawNext = selected.next!;
                final colonIdx = rawNext.indexOf('：');
                final nextBadge = (colonIdx > 0 && colonIdx <= 6) ? '下一步 · ${rawNext.substring(0, colonIdx)}' : '下一步';
                final nextTitle = (colonIdx > 0 && colonIdx <= 6) ? rawNext.substring(colonIdx + 1).trim() : rawNext;
                final waitingPlan = selected.openPlanGate != null;
                bodyChildren.add(
                  padForSideLoop(connectorAfterBlock(mainBlocks.length - 1, twoCols: twoCols, toDashedHint: true)),
                );
                bodyChildren.add(
                  padForSideLoop(
                    wrapMobileNextStep(
                      badge: nextBadge,
                      title: nextTitle,
                      trailing: waitingPlan ? '等待确认' : null,
                      child: _NextStepHintBox(nextText: rawNext, waitingPlanApproval: waitingPlan, compact: mobile),
                    ),
                  ),
                );
              }

              if (reqRow != null && reqRow.isEnded) {
                bodyChildren.add(
                  padForSideLoop(
                    (plannedSteps.isNotEmpty || selected.next != null)
                        ? _VerticalFlowArrow(compact: mobile)
                        : connectorAfterBlock(mainBlocks.length - 1, twoCols: twoCols),
                  ),
                );
                bodyChildren.add(
                  padForSideLoop(
                    _EndedTerminalBadge(
                      status: reqRow.status,
                      finishedAt: reqRow.finishedAt,
                      utcOffsetMinutes: utcOffsetMinutes,
                    ),
                  ),
                );
              }

              return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: bodyChildren);
            },
          ),
        ),
      ),
    );
  }

  Widget _buildDisplayBlock(
    BuildContext context,
    FlowDiagramSelected selected,
    FlowDiagramRequirementRow? reqRow,
    FlowDisplayBlock block, {
    required int index,
    required bool twoCols,
    required bool inSideLoop,
    required double availColumnWidth,
  }) {
    final k = cssPx(context);
    switch (block) {
      case FlowFoldedPrefixBlock():
        if (!block.expanded) {
          return _FoldedCompletedPrefixBar(
            block: block,
            selected: selected,
            reqRow: reqRow,
            mobile: mobile,
            utcOffsetMinutes: utcOffsetMinutes,
            onToggle: controller.togglePrefixExpanded,
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _FoldedCompletedPrefixBar(
              block: block,
              selected: selected,
              reqRow: reqRow,
              mobile: mobile,
              utcOffsetMinutes: utcOffsetMinutes,
              onToggle: controller.togglePrefixExpanded,
            ),
            _VerticalFlowArrow(compact: mobile),
            mobile
                ? _MobileOriginSmallNode(
                    selected: selected,
                    reqRow: reqRow,
                    utcOffsetMinutes: utcOffsetMinutes,
                    onTap: onOpenNarrowSummary,
                  )
                : _OriginPromptBox(selected: selected, reqRow: reqRow, utcOffsetMinutes: utcOffsetMinutes),
            for (final card in block.cards) ...[
              _VerticalFlowArrow(compact: mobile),
              _buildSingleCardOrGate(context, selected, card, cardMaxWidth: availColumnWidth),
            ],
          ],
        );
      case FlowRowBlock():
        if (block.cards.length == 1) {
          return _buildSingleCardOrGate(context, selected, block.cards.single, cardMaxWidth: availColumnWidth);
        }
        if (block.cards.length == 2) {
          return _buildTwoParallelColumns(
            context,
            selected,
            block.cards[0],
            block.cards[1],
            twoCols: twoCols,
            availColumnWidth: availColumnWidth,
          );
        }
        final denseParallel = mobile ? block.cards.length >= 4 : block.cards.length >= 5;
        final groupPadH = (mobile ? 6.5 : (denseParallel ? 10.0 : 11.0)) * k;
        final groupColGap = (mobile ? 6.0 : 10.0) * k;
        final groupInnerW = math.max(0.0, availColumnWidth - 2 * groupPadH);
        final eachCardW = twoCols ? math.max(0.0, (groupInnerW - groupColGap) * 0.5) : groupInnerW;
        // 3..10+ 項同時進行（如場景 `d` 的 10 項並行）：桌面與手機預設皆為雙列等高分組網格（系統字體大幅放大時自動退回單列），零水平溢出。
        return _MultiParallelGroupBox(
          cards: block.cards,
          mobile: mobile,
          twoColumns: twoCols,
          dense: denseParallel,
          buildCard: (card) => _FlowStepNodeCard(
            key: ValueKey('flow-node:${card.primary.id}'),
            snapshot: snapshot,
            teamSummary: teamSummary,
            card: card,
            selected: card.matchesSelection(controller.selectedNodeId),
            mobile: mobile,
            allowTwoLineTitle: true,
            stretchInRow: twoCols,
            compactVertical: denseParallel,
            cardMaxWidth: eachCardW,
            expandedHistory: card.chainRootId != null && controller.expandedChainRoots.contains(card.chainRootId),
            onToggleHistory: card.chainRootId == null ? null : () => controller.toggleChainHistory(card.chainRootId!),
            utcOffsetMinutes: utcOffsetMinutes,
            onTap: () => onSelectNode(card.primary.id, card.displayTitle),
            onOpenVerify: onOpenVerify,
          ),
        );
    }
  }

  Widget _buildSingleCardOrGate(
    BuildContext context,
    FlowDiagramSelected selected,
    FlowProjectedCard card, {
    double? cardMaxWidth,
  }) {
    final n = card.primary;
    final k = cssPx(context);

    if (n.isResolvedWait) {
      return _ResolvedGatePill(node: n, utcOffsetMinutes: utcOffsetMinutes);
    }

    if (n.kind == 'wait' && n.state == 'cancelled') {
      return _CancelledGatePill(node: n, utcOffsetMinutes: utcOffsetMinutes);
    }

    Widget attachOpenGateKey(Widget child) =>
        openGateKey == null ? child : KeyedSubtree(key: openGateKey, child: child);

    if (n.isOpenWait && n.gateType == 'plan') {
      if (mobile) {
        // 手機端：在流程流中直接嵌入可讀的方案正文預覽卡（附「全屏阅读 ›」右推整頁），若支援關卡提交則底部由固定操作欄接管；
        // 若後端未開 `teamFlowGates`，則顯示唯讀狀態卡而不畫按鈕。
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            if (!controller.gatesSupported) attachOpenGateKey(_ReadOnlyWaitStatusCard(node: n, asOf: snapshot.asOf)),
            if (n.document != null)
              _MobileEmbeddedPlanDocCard(document: n.document!, onOpenFull: () => onOpenFullPlanDoc(n.document!.name)),
          ],
        );
      }
      return attachOpenGateKey(
        _DesktopPlanGateCard(
          wait: n,
          asOf: snapshot.asOf,
          controller: controller,
          commentController: planCommentController,
          leaderControlAvailable: leaderControlAvailable,
          onTakeLeaderControl: onTakeLeaderControl,
          onControlDenied: onControlDenied,
        ),
      );
    }

    if (n.isOpenWait && n.gateType == 'rework') {
      return attachOpenGateKey(
        _ReworkDecisionGateCard(
          snapshot: snapshot,
          selected: selected,
          wait: n,
          controller: controller,
          teamSummary: teamSummary,
          mobile: mobile,
          leaderControlAvailable: leaderControlAvailable,
          onTakeLeaderControl: onTakeLeaderControl,
          onControlDenied: onControlDenied,
          selectedCandidateId: selectedReworkCandidateId,
          pickerExpanded: reworkPickerExpanded,
          onTogglePicker: onToggleReworkPicker,
          onPickCandidate: onPickReworkCandidate,
        ),
      );
    }

    if (n.isOpenWait) {
      return attachOpenGateKey(
        _GeneralSharedWaitCard(
          wait: n,
          asOf: snapshot.asOf,
          controller: controller,
          leaderControlAvailable: leaderControlAvailable,
          onTakeLeaderControl: onTakeLeaderControl,
          onControlDenied: onControlDenied,
        ),
      );
    }

    final expanded = card.chainRootId != null && controller.expandedChainRoots.contains(card.chainRootId);
    final nodeWidget = _FlowStepNodeCard(
      key: ValueKey('flow-node:${n.id}'),
      snapshot: snapshot,
      teamSummary: teamSummary,
      card: card,
      selected: card.matchesSelection(controller.selectedNodeId),
      mobile: mobile,
      allowTwoLineTitle: mobile,
      cardMaxWidth: cardMaxWidth,
      expandedHistory: expanded,
      onToggleHistory: card.chainRootId == null ? null : () => controller.toggleChainHistory(card.chainRootId!),
      utcOffsetMinutes: utcOffsetMinutes,
      onTap: () => onSelectNode(n.id, card.displayTitle),
      onOpenVerify: onOpenVerify,
    );

    if (expanded && card.collapsedPriorCards.isNotEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final prior in card.collapsedPriorCards) ...[
            _FlowStepNodeCard(
              key: ValueKey('flow-node:${prior.primary.id}'),
              snapshot: snapshot,
              teamSummary: teamSummary,
              card: prior,
              selected: prior.matchesSelection(controller.selectedNodeId),
              mobile: mobile,
              allowTwoLineTitle: mobile,
              cardMaxWidth: cardMaxWidth,
              utcOffsetMinutes: utcOffsetMinutes,
              onTap: () => onSelectNode(prior.primary.id, prior.displayTitle),
              onOpenVerify: onOpenVerify,
            ),
            _VerticalFlowArrow(compact: mobile),
          ],
          nodeWidget,
        ],
      );
    }

    return nodeWidget;
  }

  Widget _buildTwoParallelColumns(
    BuildContext context,
    FlowDiagramSelected selected,
    FlowProjectedCard left,
    FlowProjectedCard right, {
    required bool twoCols,
    required double availColumnWidth,
  }) {
    final k = cssPx(context);
    final c = TapTheme.colorsOf(context);

    final bothSimpleSingleCards = left.trailingChainCards.isEmpty && right.trailingChainCards.isEmpty;
    final forkLabel = formatFlowParallelGroupLabel([left.primary, right.primary]);
    final colGap = (mobile ? 7.0 : 12.0) * k;

    // 僅在手機系統字體大幅放大（無法容納雙欄）時退回單欄，且依然將「开发 · 第 3 轮 → 审查」分成上下兩個獨立節點並保留連接箭頭與退回虛線。
    if (mobile && !twoCols) {
      Widget buildFallbackBranch(FlowProjectedCard head) {
        final headExpanded = head.chainRootId != null && controller.expandedChainRoots.contains(head.chainRootId);
        final branchHasLoop = head.trailingChainCards.any(
          (tc) => tc.primary.kind == 'review' && tc.primary.state == 'rework',
        );
        final branchInset = branchHasLoop ? 12.0 * k : 0.0;
        final fallbackCardW = math.max(0.0, availColumnWidth - branchInset);
        final col = Padding(
          padding: EdgeInsets.only(right: branchInset),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _FlowStepNodeCard(
                key: ValueKey('flow-node:${head.primary.id}'),
                snapshot: snapshot,
                teamSummary: teamSummary,
                card: head,
                selected: head.matchesSelection(controller.selectedNodeId),
                mobile: true,
                allowTwoLineTitle: true,
                cardMaxWidth: fallbackCardW,
                expandedHistory: headExpanded,
                onToggleHistory: head.chainRootId == null
                    ? null
                    : () => controller.toggleChainHistory(head.chainRootId!),
                utcOffsetMinutes: utcOffsetMinutes,
                onTap: () => onSelectNode(head.primary.id, head.displayTitle),
                onOpenVerify: onOpenVerify,
              ),
              for (final tc in head.trailingChainCards) ...[
                const _VerticalFlowArrow(compact: true),
                _FlowStepNodeCard(
                  key: ValueKey('flow-node:${tc.primary.id}'),
                  snapshot: snapshot,
                  teamSummary: teamSummary,
                  card: tc,
                  selected: tc.matchesSelection(controller.selectedNodeId),
                  mobile: true,
                  allowTwoLineTitle: true,
                  cardMaxWidth: fallbackCardW,
                  utcOffsetMinutes: utcOffsetMinutes,
                  onTap: () => onSelectNode(tc.primary.id, tc.displayTitle),
                  onOpenVerify: onOpenVerify,
                ),
              ],
            ],
          ),
        );
        if (!branchHasLoop) return col;
        final retCount = head.reworkReturnCount > 0 ? head.reworkReturnCount : 3;
        return Stack(
          clipBehavior: Clip.none,
          children: [
            col,
            Positioned(
              top: 22 * k,
              bottom: 22 * k,
              right: 0,
              width: 12 * k,
              child: Semantics(
                key: const ValueKey('flow-branch-return-loop'),
                container: true,
                label: '退回 $retCount 次',
                child: CustomPaint(
                  painter: _ReturnLoopPainter(color: c.destructive, strokeWidth: 1.2 * k),
                ),
              ),
            ),
          ],
        );
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 2 * k),
              decoration: BoxDecoration(
                color: c.panelBg,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              ),
              child: Text(
                forkLabel,
                style: TapText.sans(11.0, weight: FontWeight.w600, color: c.mutedFg),
              ),
            ),
          ),
          const _VerticalFlowArrow(compact: true),
          buildFallbackBranch(left),
          const _VerticalFlowArrow(compact: true),
          buildFallbackBranch(right),
        ],
      );
    }

    const allowTopTwoLines = true;
    final rightHasReturnLoop = right.trailingChainCards.any(
      (tc) => tc.primary.kind == 'review' && tc.primary.state == 'rework',
    );
    final rightInset = rightHasReturnLoop ? (mobile ? 11.0 : 12.0) * k : 0.0;

    final singleBranchColW = math.max(0.0, (availColumnWidth - colGap) * 0.5);

    // 手機端雙欄分支：使用實測子樹高度（不經 IntrinsicHeight 估算，避免 Wrap 換行估算誤差導致下緣重疊），
    // 各分支節點內容靠上對齊、依自身自然高度收束，較短分支自底邊直接畫垂直線連至下方匯合支架。
    if (mobile) {
      Widget buildMobileParallelBranchNodes(
        FlowProjectedCard head, {
        double rightPad = 0,
        bool drawReturnLoop = false,
      }) {
        final branchCardW = math.max(0.0, singleBranchColW - rightPad);
        final headExpanded = head.chainRootId != null && controller.expandedChainRoots.contains(head.chainRootId);
        final nodesCol = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _FlowStepNodeCard(
              key: ValueKey('flow-node:${head.primary.id}'),
              snapshot: snapshot,
              teamSummary: teamSummary,
              card: head,
              selected: head.matchesSelection(controller.selectedNodeId),
              mobile: true,
              allowTwoLineTitle: true,
              stretchInRow: false,
              compactStatus: true,
              compactVertical: !bothSimpleSingleCards,
              cardMaxWidth: branchCardW,
              expandedHistory: headExpanded,
              onToggleHistory: head.chainRootId == null ? null : () => controller.toggleChainHistory(head.chainRootId!),
              utcOffsetMinutes: utcOffsetMinutes,
              onTap: () => onSelectNode(head.primary.id, head.displayTitle),
              onOpenVerify: onOpenVerify,
            ),
            if (head.primary.isQuota && head.trailingChainCards.isEmpty) ...[
              SizedBox(height: 5 * k, child: const _VerticalTailLine(dashed: true)),
              _QuotaNoActionNoteBox(node: head.primary, compact: true),
            ],
            for (final tc in head.trailingChainCards) ...[
              const _VerticalFlowArrow(compact: true),
              _FlowStepNodeCard(
                key: ValueKey('flow-node:${tc.primary.id}'),
                snapshot: snapshot,
                teamSummary: teamSummary,
                card: tc,
                selected: tc.matchesSelection(controller.selectedNodeId),
                mobile: true,
                allowTwoLineTitle: true,
                stretchInRow: false,
                compactStatus: true,
                compactVertical: true,
                cardMaxWidth: branchCardW,
                utcOffsetMinutes: utcOffsetMinutes,
                onTap: () => onSelectNode(tc.primary.id, tc.displayTitle),
                onOpenVerify: onOpenVerify,
              ),
            ],
          ],
        );

        final paddedNodes = rightPad > 0
            ? Padding(
                padding: EdgeInsets.only(right: rightPad),
                child: nodesCol,
              )
            : nodesCol;
        if (!drawReturnLoop) return paddedNodes;
        final loopRetCount = head.reworkReturnCount > 0 ? head.reworkReturnCount : 3;
        return Stack(
          clipBehavior: Clip.none,
          children: [
            paddedNodes,
            Positioned(
              top: 20 * k,
              bottom: 20 * k,
              right: 0,
              width: 11 * k,
              child: Semantics(
                key: const ValueKey('flow-branch-return-loop'),
                container: true,
                label: '退回 $loopRetCount 次',
                child: CustomPaint(
                  painter: _ReturnLoopPainter(color: c.destructive, strokeWidth: 1.2 * k),
                ),
              ),
            ),
          ],
        );
      }

      final leftLast = left.trailingChainCards.isNotEmpty ? left.trailingChainCards.last.primary : left.primary;
      final rightLast = right.trailingChainCards.isNotEmpty ? right.trailingChainCards.last.primary : right.primary;
      final tailLineCol = mix(c.fg, 0.18, c.border, space: MixSpace.srgb);

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _ParallelForkHeader(label: forkLabel, colGap: colGap, rightInset: rightInset, compact: true),
          _MobileTwoBranchParallelRow(
            left: buildMobileParallelBranchNodes(left),
            right: buildMobileParallelBranchNodes(right, rightPad: rightInset, drawReturnLoop: rightHasReturnLoop),
            colGap: colGap,
            rightInset: rightInset,
            leftTailDashed: !leftLast.isCompletedCleanly,
            rightTailDashed: !rightLast.isCompletedCleanly,
            lineColor: tailLineCol,
            strokeWidth: 1.15 * k,
          ),
        ],
      );
    }

    // 桌面端雙欄分支：頂部兩張首卡等高對齊，分支線、匯合線與右側退回虛線一致呈現。

    Widget buildTopHeadCard(FlowProjectedCard head, {double rightPad = 0}) {
      final headExpanded = head.chainRootId != null && controller.expandedChainRoots.contains(head.chainRootId);
      final cardWidget = _FlowStepNodeCard(
        key: ValueKey('flow-node:${head.primary.id}'),
        snapshot: snapshot,
        teamSummary: teamSummary,
        card: head,
        selected: head.matchesSelection(controller.selectedNodeId),
        mobile: mobile,
        allowTwoLineTitle: allowTopTwoLines,
        stretchInRow: true,
        compactVertical: mobile && !bothSimpleSingleCards,
        expandedHistory: headExpanded,
        onToggleHistory: head.chainRootId == null ? null : () => controller.toggleChainHistory(head.chainRootId!),
        utcOffsetMinutes: utcOffsetMinutes,
        onTap: () => onSelectNode(head.primary.id, head.displayTitle),
        onOpenVerify: onOpenVerify,
      );
      return rightPad > 0
          ? Padding(
              padding: EdgeInsets.only(right: rightPad),
              child: cardWidget,
            )
          : cardWidget;
    }

    final topEqualRow = _EqualHeightTwoColumnRow(
      gap: colGap,
      left: buildTopHeadCard(left),
      right: buildTopHeadCard(right, rightPad: rightInset),
    );

    final hasLowerPart = !bothSimpleSingleCards || left.primary.isQuota || right.primary.isQuota;

    if (!hasLowerPart) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _ParallelForkHeader(label: forkLabel, colGap: colGap, rightInset: rightInset, compact: mobile),
          topEqualRow,
        ],
      );
    }

    // 任一分支下方有額度耗盡免操作說明或返工審查後續卡時：短分支底部直接延伸垂直虛線／實線至匯合支架，零斷線空白。
    Widget buildLowerBranchColumn(FlowProjectedCard head, {double rightPad = 0}) {
      final lastNode = head.trailingChainCards.isNotEmpty ? head.trailingChainCards.last.primary : head.primary;
      final tailDashed = !lastNode.isCompletedCleanly;
      final col = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (head.primary.isQuota && head.trailingChainCards.isEmpty) ...[
            SizedBox(height: (mobile ? 5 : 8) * k, child: const _VerticalTailLine(dashed: true)),
            _QuotaNoActionNoteBox(node: head.primary, compact: mobile),
          ],
          for (final tc in head.trailingChainCards) ...[
            _VerticalFlowArrow(compact: mobile),
            _FlowStepNodeCard(
              key: ValueKey('flow-node:${tc.primary.id}'),
              snapshot: snapshot,
              teamSummary: teamSummary,
              card: tc,
              selected: tc.matchesSelection(controller.selectedNodeId),
              mobile: mobile,
              allowTwoLineTitle: true,
              compactVertical: mobile,
              utcOffsetMinutes: utcOffsetMinutes,
              onTap: () => onSelectNode(tc.primary.id, tc.displayTitle),
              onOpenVerify: onOpenVerify,
            ),
          ],
          Expanded(child: _VerticalTailLine(dashed: tailDashed)),
        ],
      );
      return rightPad > 0
          ? Padding(
              padding: EdgeInsets.only(right: rightPad),
              child: col,
            )
          : col;
    }

    final lowerRow = IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: buildLowerBranchColumn(left)),
          SizedBox(width: colGap),
          Expanded(child: buildLowerBranchColumn(right, rightPad: rightInset)),
        ],
      ),
    );

    final loopRetCount = right.reworkReturnCount > 0 ? right.reworkReturnCount : 3;
    final bodyStack = rightHasReturnLoop
        ? Stack(
            clipBehavior: Clip.none,
            children: [
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [topEqualRow, lowerRow]),
              Positioned(
                top: (mobile ? 21 : 26) * k,
                bottom: (mobile ? 21 : 26) * k,
                right: 0,
                width: (mobile ? 11 : 12) * k,
                child: Semantics(
                  key: const ValueKey('flow-branch-return-loop'),
                  container: true,
                  label: '退回 $loopRetCount 次',
                  child: CustomPaint(
                    painter: _ReturnLoopPainter(color: c.destructive, strokeWidth: 1.2 * k),
                  ),
                ),
              ),
            ],
          )
        : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [topEqualRow, lowerRow]);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ParallelForkHeader(label: forkLabel, colGap: colGap, rightInset: rightInset, compact: mobile),
        bodyStack,
      ],
    );
  }
}

class _DemandFlowHeader extends StatelessWidget {
  const _DemandFlowHeader({
    required this.snapshot,
    required this.selected,
    this.reqRow,
    required this.mobile,
    required this.showSummaryTrigger,
    required this.onOpenSummary,
    this.utcOffsetMinutes,
  });

  final FlowDiagramSnapshot snapshot;
  final FlowDiagramSelected selected;
  final FlowDiagramRequirementRow? reqRow;
  final bool mobile;
  final bool showSummaryTrigger;
  final VoidCallback onOpenSummary;
  final int? utcOffsetMinutes;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);

    final id = reqRow?.id ?? selected.id;
    final title = reqRow?.title ?? selected.id;
    final planGate = selected.openPlanGate;
    final reworkGate = selected.openReworkGate;

    final queuedInSelected = selected.nodes.where((n) => n.kind == 'task' && n.isQueued).length;

    // 狀態膠囊文字與配色（方案確認等待時長已在左欄與決定卡顯示，標題標籤只寫「方案确认」）。
    String? badgeText;
    var badgeWarning = false;
    if (planGate != null) {
      badgeText = '方案确认';
      badgeWarning = true;
    } else if (reworkGate != null) {
      final retCount = reworkGate.returns.isNotEmpty ? reworkGate.returns.length : 3;
      badgeText = '退回达 $retCount 次 · 等你决定';
      badgeWarning = true;
    } else if (reqRow != null && reqRow!.taskCount > 0) {
      if (reqRow!.activeCount >= 3) {
        badgeText = [
          '已完成 ${reqRow!.doneCount}/${reqRow!.taskCount} 项',
          '同时进行 ${reqRow!.activeCount} 项',
          if (queuedInSelected > 0) '排队 $queuedInSelected 项',
        ].join(' · ');
      } else {
        badgeText = reqRow!.summary ?? '已完成 ${reqRow!.doneCount}/${reqRow!.taskCount}';
      }
    } else if (reqRow?.summary != null) {
      badgeText = reqRow!.summary;
    }

    final reworkCount = selected.nodes.where((n) => n.kind == 'review' && n.state == 'rework').length;
    final elapsedPart = (reqRow != null && reqRow!.createdAt > 0 && snapshot.asOf >= reqRow!.createdAt)
        ? ((snapshot.asOf - reqRow!.createdAt) < 60000
              ? '已进行不到 1 分钟'
              : '已进行 ${formatFlowDuration(snapshot.asOf - reqRow!.createdAt)}')
        : null;

    if (mobile) {
      final mobileCoreParts = <String>[
        if (reqRow != null && reqRow!.taskCount > 0) '已完成 ${reqRow!.doneCount}/${reqRow!.taskCount} 项',
        if (reqRow != null && reqRow!.activeCount >= 2) '同时进行 ${reqRow!.activeCount} 项',
        if (queuedInSelected > 0)
          (reqRow != null && reqRow!.activeCount > 0)
              ? '排队 $queuedInSelected 项'
              : (queuedInSelected >= 2 ? '排队 $queuedInSelected 项' : '排队中'),
        if (reworkCount > 0) reworkGate != null ? '连续退回 $reworkCount 次' : '退回过 $reworkCount 次',
      ];
      final mobileFullParts = <String>[...mobileCoreParts, ?elapsedPart];
      if (mobileFullParts.isEmpty) return const SizedBox.shrink();
      return LayoutBuilder(
        builder: (context, box) {
          final style = TapText.sans(11.6, color: c.mutedFg);
          final fullText = mobileFullParts.join(' · ');
          if (mobileCoreParts.isEmpty || elapsedPart == null || !box.maxWidth.isFinite) {
            return Text(fullText, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
          }
          final tp = TextPainter(
            text: TextSpan(text: fullText, style: DefaultTextStyle.of(context).style.merge(style)),
            maxLines: 1,
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
          )..layout(maxWidth: double.infinity);
          final fits = tp.width <= box.maxWidth;
          tp.dispose();
          return Text(
            fits ? fullText : mobileCoreParts.join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
          );
        },
      );
    }

    final nextSubtitle = formatFlowNextSubtitle(selected.next);
    final metaParts = <String>[
      if (reqRow != null && reqRow!.createdAt > 0)
        '${formatFlowClock(reqRow!.createdAt, utcOffsetMinutes: utcOffsetMinutes)} 建立',
      ?elapsedPart,
      if (reworkCount > 0) reworkGate != null ? '连续退回 $reworkCount 次' : '退回过 $reworkCount 次',
      ?nextSubtitle,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 5 * k,
      children: [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8 * k,
          runSpacing: 4 * k,
          children: [
            Text(
              '$id  $title',
              style: TapText.sans(15.2, weight: FontWeight.w700, color: c.fg),
            ),
            if (badgeText != null) _StatusBadgePill(label: badgeText, warning: badgeWarning),
            if (reqRow != null && reqRow!.quotaCount > 0) _QuotaBadgePill(count: reqRow!.quotaCount),
            if (showSummaryTrigger)
              _InlineLinkButton(label: planGate?.document != null ? '查看方案正文 ›' : '本需求摘要 ›', onTap: onOpenSummary),
          ],
        ),
        if (metaParts.isNotEmpty) Text(metaParts.join(' · '), style: TapText.sans(11.6, color: c.mutedFg)),
      ],
    );
  }
}

class _StatusBadgePill extends StatelessWidget {
  const _StatusBadgePill({required this.label, required this.warning});

  final String label;
  final bool warning;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final accent = warning ? c.warning : c.brand;
    final bg = mix(accent, theme.dark ? 0.16 : 0.10, c.panelBg, space: MixSpace.srgb);
    final fg = warning ? mix(c.warning, theme.dark ? 0.92 : 0.86, c.fg, space: MixSpace.srgb) : c.brand;

    return Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2 * k),
      decoration: BoxDecoration(
        color: bg,
        border: warning
            ? Border.all(
                color: mix(c.warning, 0.35, c.border, space: MixSpace.srgb),
                width: k,
              )
            : null,
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * k,
        children: [
          if (warning)
            Container(
              width: 6 * k,
              height: 6 * k,
              decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
            ),
          Text(
            label,
            style: TapText.sans(11.0, weight: FontWeight.w600, color: fg),
          ),
        ],
      ),
    );
  }
}

class _QuotaBadgePill extends StatelessWidget {
  const _QuotaBadgePill({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final k = cssPx(context);
    final accent = _quotaAccent(theme);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2 * k),
      decoration: BoxDecoration(
        color: _quotaSoftBg(theme),
        border: Border.all(color: _quotaBorder(theme), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Text(
        '■ $count 项等待额度恢复',
        style: TapText.sans(11.0, weight: FontWeight.w600, color: accent),
      ),
    );
  }
}

class _MobileOriginSmallNode extends StatelessWidget {
  const _MobileOriginSmallNode({required this.selected, this.reqRow, this.utcOffsetMinutes, this.onTap});

  final FlowDiagramSelected selected;
  final FlowDiagramRequirementRow? reqRow;
  final int? utcOffsetMinutes;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final createdClock = (reqRow != null && reqRow!.createdAt > 0)
        ? formatFlowClock(reqRow!.createdAt, utcOffsetMinutes: utcOffsetMinutes)
        : null;
    final original = selected.original;
    final summaryText = original != null ? '“$original”' : (reqRow?.title ?? selected.id);
    final headTag = ['起点', ?createdClock].join(' ');

    final pill = Container(
      key: const ValueKey('flow-mobile-origin-small-node'),
      padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: 6 * k),
      decoration: BoxDecoration(
        color: mix(c.fg, theme.dark ? 0.045 : 0.028, c.panelBg, space: MixSpace.srgb),
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(14 * k),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6 * k,
        children: [
          Text(
            headTag,
            style: TapText.sans(11.2, height: 15.5, weight: FontWeight.w600, color: c.mutedFg),
          ),
          Flexible(
            child: Text(
              summaryText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(11.6, height: 16.0, color: c.fg),
            ),
          ),
        ],
      ),
    );

    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 292 * k),
        child: onTap == null
            ? pill
            : TouchHitPad(
                minWidth: 44,
                minHeight: 44,
                enabled: touch,
                child: FocusTap(
                  onTap: onTap,
                  radius: 14 * k,
                  unit: k,
                  child: Semantics(
                    container: true,
                    button: true,
                    label: '$headTag，$summaryText，点击查看需求摘要',
                    onTap: onTap,
                    excludeSemantics: true,
                    child: NoSelectTap(behavior: HitTestBehavior.opaque, onTap: onTap, child: pill),
                  ),
                ),
              ),
      ),
    );
  }
}

class _OriginPromptBox extends StatelessWidget {
  const _OriginPromptBox({required this.selected, this.reqRow, this.utcOffsetMinutes});

  final FlowDiagramSelected selected;
  final FlowDiagramRequirementRow? reqRow;
  final int? utcOffsetMinutes;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final createdClock = (reqRow != null && reqRow!.createdAt > 0)
        ? formatFlowClock(reqRow!.createdAt, utcOffsetMinutes: utcOffsetMinutes)
        : null;
    final original = selected.original;

    return Container(
      padding: EdgeInsets.fromLTRB(12 * k, 9 * k, 12 * k, 9 * k),
      decoration: BoxDecoration(
        color: mix(c.fg, theme.dark ? 0.045 : 0.028, c.panelBg, space: MixSpace.srgb),
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: original == null
          ? Row(
              children: [
                Expanded(
                  child: Text(
                    '起点 · ${reqRow?.title ?? selected.id}',
                    style: TapText.sans(12.0, weight: FontWeight.w600, color: c.fg2),
                  ),
                ),
                if (createdClock != null) Text(createdClock, style: TapText.mono(11.2, color: c.mutedFg)),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4 * k,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '起点 · 你的需求原话',
                        style: TapText.sans(11.4, weight: FontWeight.w600, color: c.mutedFg),
                      ),
                    ),
                    if (createdClock != null) Text(createdClock, style: TapText.mono(11.2, color: c.mutedFg)),
                  ],
                ),
                Text('“$original”', style: TapText.sans(12.5, height: 18.5, color: c.fg)),
              ],
            ),
    );
  }
}

/// 步驟節點卡：
/// 第 1 區：階段標籤 + 任務名稱（一般單行省略；手機並排雙卡與桌面三項以上並行窄卡最多兩行、第二行省略）；
/// 第 2 行：成員色點 + 成員名 · CLI · 模型（寬度不足先省 CLI 名稱、無模型快照且非執行中時隱藏模型）；
/// 第 3 行：狀態與耗時 + 右側已交付檔案增減行數（同列並排等高時貼齊卡片底部）。
class _FlowStepNodeCard extends StatefulWidget {
  const _FlowStepNodeCard({
    super.key,
    required this.snapshot,
    this.teamSummary,
    required this.card,
    required this.selected,
    required this.mobile,
    this.allowTwoLineTitle = false,
    this.stretchInRow = false,
    this.compactStatus = false,
    this.compactVertical = false,
    this.cardMaxWidth,
    this.expandedHistory = false,
    this.onToggleHistory,
    this.utcOffsetMinutes,
    required this.onTap,
    this.onOpenVerify,
  });

  final FlowDiagramSnapshot snapshot;
  final TeamSummary? teamSummary;
  final FlowProjectedCard card;
  final bool selected;
  final bool mobile;
  final bool allowTwoLineTitle;
  final bool stretchInRow;
  final bool compactStatus;
  final bool compactVertical;
  final double? cardMaxWidth;
  final bool expandedHistory;
  final VoidCallback? onToggleHistory;
  final int? utcOffsetMinutes;
  final VoidCallback onTap;
  final ValueChanged<String>? onOpenVerify;

  @override
  State<_FlowStepNodeCard> createState() => _FlowStepNodeCardState();
}

class _FlowStepNodeCardState extends State<_FlowStepNodeCard> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final card = widget.card;
    final n = card.primary;
    final ownerId = card.displayOwnerId;
    final owner = ownerId != null ? widget.snapshot.memberById[ownerId] : null;
    final modelSourceNode = card.pairedTask ?? n;
    final model = resolveFlowNodeModel(modelSourceNode, owner);

    final isRunning = n.isRunning;
    final isQueued = n.isQueued;
    final isQuota = n.isQuota;
    final isReworkReview = n.kind == 'review' && n.state == 'rework';
    final isFailed = isReworkReview || n.state == 'failed' || n.state == 'blocked' || n.state == 'interrupted';

    // 卡片邊框與面色（sRGB）。
    final Color borderCol;
    final double borderW;
    if (widget.selected) {
      borderCol = isFailed ? c.destructive : c.brand;
      borderW = 1.6 * k;
    } else if (isFailed) {
      borderCol = mix(c.destructive, 0.45, c.border, space: MixSpace.srgb);
      borderW = k;
    } else if (isQuota) {
      borderCol = _quotaBorder(theme);
      borderW = k;
    } else if (isRunning) {
      borderCol = mix(c.brand, 0.42, c.border, space: MixSpace.srgb);
      borderW = k;
    } else {
      borderCol = _hover ? mix(c.fg, 0.16, c.border, space: MixSpace.srgb) : c.border;
      borderW = k;
    }

    final bg = widget.selected
        ? mix(isFailed ? c.destructive : c.brand, theme.dark ? 0.08 : 0.035, c.panelBg, space: MixSpace.srgb)
        : isQuota
        ? _quotaSoftBg(theme)
        : (_hover ? mix(c.fg, theme.dark ? 0.04 : 0.02, c.panelBg, space: MixSpace.srgb) : c.panelBg);

    // 第 1 行：階段標籤。
    final baseStage = flowStageLabel(card.displayStage);
    final stageBadgeText = (card.reworkRoundCount > 1 && n.kind == 'task')
        ? '$baseStage · 第 ${card.reworkRoundCount} 轮'
        : baseStage;
    final Color stageAccent = isFailed
        ? c.destructive
        : isQuota
        ? _quotaAccent(theme)
        : isRunning
        ? c.brand
        : (n.isCompletedCleanly ? c.success : c.mutedFg);

    // 第 2 行：成員或系統批次資訊。
    final String? ownerFullSemantics;
    final String? secondLineMeta;
    if (owner != null) {
      ownerFullSemantics = [owner.name, flowAgentDisplayName(owner.agent), ?model].join(' · ');
      secondLineMeta = null;
    } else if (n.kind == 'merge') {
      ownerFullSemantics = null;
      secondLineMeta = [
        if (n.batchId != null) '批次 ${n.batchId}',
        if (n.mergedCommit != null) '提交 ${n.mergedCommit}',
      ].join(' · ');
    } else if (n.kind == 'verify') {
      ownerFullSemantics = null;
      secondLineMeta = n.batchId != null ? '批次 ${n.batchId}' : '系统自动验证';
    } else {
      ownerFullSemantics = null;
      secondLineMeta = null;
    }

    // 第 3 行：狀態＋耗時＋已交付差異／歷史切換（排隊中不顯示耗時、不用品牌色圓點）。
    final elapsedNode = card.pairedTask ?? n;
    final singleDurMs = isQueued ? null : flowNodeElapsedMs(elapsedNode, asOf: widget.snapshot.asOf);
    final durMs = isQueued ? null : (card.cumulativeDurationMs ?? singleDurMs);
    final durText = durMs != null ? formatFlowDuration(durMs) : null;

    final String statusText;
    String? fallbackStatusText;
    final Color statusColor;
    var statusWeight = FontWeight.w600;
    if (isReworkReview) {
      final idxLabel = card.returnIndex != null ? '第 ${card.returnIndex} 次退回' : '审查退回';
      final must = n.counts?.must ?? 0;
      statusText = ['✕ $idxLabel', if (must > 0) '必改 $must 项'].join(' · ');
      statusColor = c.destructive;
    } else if (isQuota) {
      final resetClock = n.quota?.resetsAt != null
          ? '预计 ${formatFlowClock(n.quota!.resetsAt!, utcOffsetMinutes: widget.utcOffsetMinutes)} 重置'
          : null;
      statusText = ['■ 额度已用尽', ?resetClock].join(' · ');
      statusColor = _quotaAccent(theme);
    } else if (isQueued) {
      statusText = n.waitingForTask != null ? '排队中 · 等待 ${n.waitingForTask} 完成' : '排队中';
      if (n.waitingForTask != null) fallbackStatusText = '排队中';
      statusColor = c.mutedFg;
      statusWeight = FontWeight.w500;
    } else if (isRunning) {
      statusText = ['● 进行中', ?durText].join(' · ');
      statusColor = c.brand;
    } else if (n.state == 'failed') {
      statusText = ['✕ 未通过', ?durText].join(' · ');
      statusColor = c.destructive;
    } else if (n.state == 'blocked' || n.state == 'interrupted') {
      statusText = ['已暂停', ?durText].join(' · ');
      statusColor = c.mutedFg;
    } else if (card.cumulativeDurationMs != null && n.state == 'done') {
      statusText = [
        if (card.reworkReturnCount == 0 || card.trailingChainCards.isEmpty) '✓ 已完成',
        if (durText != null) '累计 $durText',
      ].join(' · ');
      statusColor = card.trailingChainCards.isEmpty ? c.success : c.fg2;
    } else if (n.isCompletedCleanly) {
      statusText = ['✓ 已完成', ?durText].join(' · ');
      statusColor = c.success;
    } else {
      statusText = [n.state, ?durText].join(' · ');
      statusColor = c.mutedFg;
    }

    final changes = (n.state == 'done') ? n.changes : null;
    final taskCode = card.displayTaskCode;

    if (widget.mobile) {
      return _buildMobileCompactNode(
        context: context,
        theme: theme,
        c: c,
        k: k,
        touch: touch,
        card: card,
        n: n,
        taskCode: taskCode,
        ownerId: ownerId,
        owner: owner,
        secondLineMeta: secondLineMeta,
        baseStage: baseStage,
        stageBadgeText: stageBadgeText,
        stageAccent: stageAccent,
        borderCol: borderCol,
        borderW: borderW,
        bg: bg,
        durText: durText,
        statusText: statusText,
        statusColor: statusColor,
        statusWeight: statusWeight,
        isReworkReview: isReworkReview,
        isQuota: isQuota,
        isRunning: isRunning,
        isQueued: isQueued,
      );
    }

    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        button: true,
        selected: widget.selected,
        label: [
          stageBadgeText,
          if (taskCode != null) '任务 $taskCode',
          card.displayTitle,
          ?ownerFullSemantics,
          statusText,
        ].join('，'),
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
              padding: widget.compactVertical
                  ? EdgeInsets.fromLTRB(10 * k, 5.5 * k, 10 * k, 5.0 * k)
                  : (widget.mobile && widget.stretchInRow
                        ? EdgeInsets.fromLTRB(9.5 * k, 8.5 * k, 8.5 * k, 8.5 * k)
                        : EdgeInsets.fromLTRB(11 * k, 8.5 * k, 11 * k, 8.5 * k)),
              decoration: BoxDecoration(
                color: bg,
                border: Border.all(color: borderCol, width: borderW),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Column(
                mainAxisSize: widget.stretchInRow ? MainAxisSize.max : MainAxisSize.min,
                mainAxisAlignment: widget.stretchInRow ? MainAxisAlignment.spaceBetween : MainAxisAlignment.start,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 第 1 區：階段標籤 + 標題（並排窄卡最多兩行、第二行才省略）+ 右側說明灰等寬任務編號（永不截斷）
                  Padding(
                    padding: EdgeInsets.only(bottom: (widget.compactVertical ? 2.5 : 4.5) * k),
                    child: Row(
                      crossAxisAlignment: widget.allowTwoLineTitle
                          ? CrossAxisAlignment.start
                          : CrossAxisAlignment.center,
                      spacing: 6 * k,
                      children: [
                        Padding(
                          padding: EdgeInsets.only(top: widget.allowTwoLineTitle ? 1.0 * k : 0),
                          child: Container(
                            padding: EdgeInsets.symmetric(horizontal: 5.5 * k, vertical: 1 * k),
                            decoration: BoxDecoration(
                              color: mix(stageAccent, theme.dark ? 0.18 : 0.10, c.panelBg, space: MixSpace.srgb),
                              borderRadius: BorderRadius.circular(4 * k),
                            ),
                            child: Text(
                              stageBadgeText,
                              style: TapText.sans(10.8, height: 15.0, weight: FontWeight.w600, color: stageAccent),
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            card.displayTitle,
                            maxLines: widget.allowTwoLineTitle ? 2 : 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(12.8, height: 18.0, weight: FontWeight.w700, color: c.fg),
                          ),
                        ),
                        if (!widget.mobile && taskCode != null)
                          Padding(
                            padding: EdgeInsets.only(top: widget.allowTwoLineTitle ? 1.5 * k : 0),
                            child: Text(
                              taskCode,
                              maxLines: 1,
                              style: TapText.mono(
                                11.4,
                                height: 15.0,
                                weight: FontWeight.w500,
                                color: c.mutedFg,
                              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                            ),
                          ),
                        if (widget.mobile)
                          Padding(
                            padding: EdgeInsets.only(top: widget.allowTwoLineTitle ? 2.5 * k : 0),
                            child: TapIconView(TapIcon.chevronRight, size: 13 * k, color: c.mutedFg),
                          ),
                      ],
                    ),
                  ),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: (widget.compactVertical ? 2.0 : 4.5) * k,
                    children: [
                      // 第 2 行：成員色點 + 姓名 + CLI + 模型（嚴格單行，窄卡依序省 CLI、模型）
                      SizedBox(
                        height: (widget.compactVertical ? 16.0 : 17.0) * k,
                        child: Row(
                          spacing: 5 * k,
                          children: [
                            if (owner != null) ...[
                              MemberColorDot(
                                size: 7 * k,
                                isLeader: _isDiagramMemberLeader(
                                  widget.snapshot,
                                  ownerId,
                                  teamSummary: widget.teamSummary,
                                ),
                                color: _resolveDiagramMemberColor(
                                  theme,
                                  widget.snapshot,
                                  ownerId,
                                  teamSummary: widget.teamSummary,
                                ),
                              ),
                              Expanded(
                                child: _MemberAgentModelText(
                                  ownerName: owner.name,
                                  agentLabel: flowAgentDisplayName(owner.agent),
                                  model: model,
                                  style: TapText.sans(11.4, height: 16.0, color: c.mutedFg),
                                  omitAgentAlways: widget.mobile,
                                ),
                              ),
                            ] else if (secondLineMeta != null && secondLineMeta.isNotEmpty)
                              Expanded(
                                child: Text(
                                  secondLineMeta,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(11.4, height: 16.0, color: c.mutedFg),
                                ),
                              )
                            else
                              Expanded(
                                child: Text(
                                  baseStage,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(11.4, height: 16.0, color: c.mutedFg),
                                ),
                              ),
                          ],
                        ),
                      ),
                      // 第 3 行：狀態與耗時 + 右側已交付增減行數／歷史輪次／日誌（寬度不足時先省略改動行數，絕不切字）
                      SizedBox(
                        height: (widget.compactVertical ? 17.5 : 20.0) * k,
                        child: LayoutBuilder(
                          builder: (context, rowBox) {
                            final hasHistoryBtn =
                                widget.onToggleHistory != null &&
                                (card.collapsedPriorCards.isNotEmpty || widget.expandedHistory);
                            final historyLabel = widget.expandedHistory
                                ? '收起历史 ▴'
                                : '前 ${card.reworkRoundCount - 1} 轮 ▾';
                            final hasChanges = changes != null && (changes.added > 0 || changes.removed > 0);
                            var showChanges = hasChanges;
                            var effectiveStatusText = statusText;
                            if (rowBox.maxWidth.isFinite) {
                              final baseStyle = DefaultTextStyle.of(context).style;
                              final scaler = MediaQuery.textScalerOf(context);
                              final dir = Directionality.of(context);
                              double measureText(String text, TextStyle s) {
                                final tp = TextPainter(
                                  text: TextSpan(text: text, style: baseStyle.merge(s)),
                                  maxLines: 1,
                                  textDirection: dir,
                                  textScaler: scaler,
                                )..layout(maxWidth: double.infinity);
                                final w = tp.width;
                                tp.dispose();
                                return w;
                              }

                              if (fallbackStatusText != null) {
                                final historyExtra = hasHistoryBtn
                                    ? measureText(
                                            historyLabel,
                                            TapText.sans(11.8, height: 16.0, weight: FontWeight.w500),
                                          ) +
                                          18 * k
                                    : 0.0;
                                final neededStatus =
                                    measureText(statusText, TapText.sans(11.5, height: 16.0, weight: statusWeight)) +
                                    historyExtra;
                                if (neededStatus > rowBox.maxWidth) {
                                  effectiveStatusText = fallbackStatusText;
                                }
                              }

                              if (showChanges && hasHistoryBtn) {
                                final needed =
                                    measureText(
                                      effectiveStatusText,
                                      TapText.sans(11.5, height: 16.0, weight: statusWeight),
                                    ) +
                                    measureText(
                                      '+${changes.added} −${changes.removed}',
                                      TapText.mono(11.0, height: 16.0, weight: FontWeight.w600),
                                    ) +
                                    measureText(
                                      historyLabel,
                                      TapText.sans(11.8, height: 16.0, weight: FontWeight.w500),
                                    ) +
                                    30 * k;
                                if (needed > rowBox.maxWidth) {
                                  showChanges = false;
                                }
                              }
                            }

                            return Row(
                              spacing: 6 * k,
                              children: [
                                Expanded(
                                  child: Text(
                                    effectiveStatusText,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TapText.sans(11.5, height: 16.0, weight: statusWeight, color: statusColor),
                                  ),
                                ),
                                if (isReworkReview && singleDurMs != null)
                                  Text(
                                    formatFlowDuration(singleDurMs),
                                    style: TapText.sans(11.2, height: 16.0, color: c.mutedFg),
                                  ),
                                if (showChanges)
                                  RichText(
                                    text: TextSpan(
                                      style: TapText.mono(11.0, height: 16.0, weight: FontWeight.w600),
                                      children: [
                                        TextSpan(
                                          text: '+${changes!.added}',
                                          style: TextStyle(color: c.success),
                                        ),
                                        TextSpan(
                                          text: ' −${changes.removed}',
                                          style: TextStyle(color: c.destructive),
                                        ),
                                      ],
                                    ),
                                  )
                                else if (!widget.mobile &&
                                    n.isCompletedCleanly &&
                                    n.result != null &&
                                    widget.onToggleHistory == null)
                                  ConstrainedBox(
                                    constraints: BoxConstraints(maxWidth: 160 * k),
                                    child: Text(
                                      cleanFlowInlineText(n.result!),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: TextAlign.right,
                                      style: TapText.sans(11.0, height: 16.0, color: c.mutedFg),
                                    ),
                                  ),
                                if (hasHistoryBtn)
                                  _InlineLinkButton(
                                    key: ValueKey('flow-chain-toggle:${card.chainRootId}'),
                                    label: historyLabel,
                                    color: c.mutedFg,
                                    compactVertical: true,
                                    onTap: widget.onToggleHistory!,
                                  ),
                                if (n.kind == 'verify' &&
                                    n.state == 'failed' &&
                                    n.jobId != null &&
                                    widget.onOpenVerify != null)
                                  _InlineLinkButton(
                                    label: '查看日志 ›',
                                    color: c.destructive,
                                    compactVertical: true,
                                    onTap: () => widget.onOpenVerify!(n.jobId!),
                                  ),
                              ],
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMobileCompactNode({
    required BuildContext context,
    required TapTheme theme,
    required TapColors c,
    required double k,
    required bool touch,
    required FlowProjectedCard card,
    required FlowDiagramNode n,
    required String? taskCode,
    required String? ownerId,
    required FlowDiagramMember? owner,
    required String? secondLineMeta,
    required String baseStage,
    required String stageBadgeText,
    required Color stageAccent,
    required Color borderCol,
    required double borderW,
    required Color bg,
    required String? durText,
    required String statusText,
    required Color statusColor,
    required FontWeight statusWeight,
    required bool isReworkReview,
    required bool isQuota,
    required bool isRunning,
    required bool isQueued,
  }) {
    final String shortStatus;
    String? durYieldStatus;
    if (isReworkReview) {
      final idxLabel = card.returnIndex != null ? '第 ${card.returnIndex} 次退回' : '审查退回';
      shortStatus = '✕ $idxLabel';
    } else if (isQuota) {
      final rc = n.quota?.resetsAt != null
          ? formatFlowClock(n.quota!.resetsAt!, utcOffsetMinutes: widget.utcOffsetMinutes)
          : null;
      shortStatus = ['■ 额度用尽', ?rc].join(' ');
      if (rc != null) durYieldStatus = '■ 额度用尽';
    } else if (isQueued) {
      shortStatus = n.waitingForTask != null ? '排队中 · 等待 ${n.waitingForTask} 完成' : '排队中';
      if (n.waitingForTask != null) durYieldStatus = '排队中';
    } else if (isRunning) {
      shortStatus = durText != null ? '● 进行中 $durText' : '● 进行中';
      if (durText != null) durYieldStatus = '● 进行中';
    } else if (n.state == 'failed') {
      shortStatus = durText != null ? '✕ 未通过 $durText' : '✕ 未通过';
      if (durText != null) durYieldStatus = '✕ 未通过';
    } else if (n.state == 'blocked' || n.state == 'interrupted') {
      shortStatus = durText != null ? '已暂停 $durText' : '已暂停';
      if (durText != null) durYieldStatus = '已暂停';
    } else if (card.cumulativeDurationMs != null && n.state == 'done') {
      final prefix = (card.reworkReturnCount == 0 || card.trailingChainCards.isEmpty) ? '✓ ' : '';
      shortStatus = durText != null ? '$prefix累计 $durText' : '$prefix已完成';
      if (durText != null) durYieldStatus = '$prefix已完成';
    } else if (n.isCompletedCleanly) {
      shortStatus = durText != null ? '✓ $durText' : '✓ 已完成';
      if (durText != null) durYieldStatus = '✓';
    } else {
      shortStatus = [n.state, ?durText].join(' ');
      if (durText != null) durYieldStatus = n.state;
    }

    final ownerLabel = owner?.name ?? ((secondLineMeta != null && secondLineMeta.isNotEmpty) ? secondLineMeta : null);
    final hasHistoryBtn =
        widget.onToggleHistory != null && (card.collapsedPriorCards.isNotEmpty || widget.expandedHistory);
    final historyLabel = widget.expandedHistory ? '收起 ▴' : '前 ${card.reworkRoundCount - 1} 轮 ▾';
    final hasLogBtn = n.kind == 'verify' && n.state == 'failed' && n.jobId != null && widget.onOpenVerify != null;

    final padH = (widget.compactVertical ? 7.5 : 9.0) * k;
    final padV = (widget.compactVertical ? 5.0 : 6.5) * k;
    final titleSize = widget.compactVertical ? 12.0 : 12.3;
    const metaSize = 11.1;

    return TouchHitPad(
      minWidth: 44,
      minHeight: 44,
      enabled: touch,
      child: FocusTap(
        onTap: widget.onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          selected: widget.selected,
          label: [
            stageBadgeText,
            if (taskCode != null) '任务 $taskCode',
            card.displayTitle,
            ?ownerLabel,
            statusText,
          ].join('，'),
          onTap: widget.onTap,
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: 44.0 * k),
              padding: EdgeInsets.fromLTRB(padH, padV, padH, padV),
              decoration: BoxDecoration(
                color: bg,
                border: Border.all(color: borderCol, width: borderW),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Column(
                mainAxisSize: widget.stretchInRow ? MainAxisSize.max : MainAxisSize.min,
                mainAxisAlignment: widget.stretchInRow ? MainAxisAlignment.spaceBetween : MainAxisAlignment.start,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: (widget.compactVertical ? 2.5 : 3.5) * k,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 5 * k,
                    children: [
                      Padding(
                        padding: EdgeInsets.only(top: 1.0 * k),
                        child: Container(
                          padding: EdgeInsets.symmetric(horizontal: 4.5 * k, vertical: 1.0 * k),
                          decoration: BoxDecoration(
                            color: mix(stageAccent, theme.dark ? 0.18 : 0.10, c.panelBg, space: MixSpace.srgb),
                            borderRadius: BorderRadius.circular(4 * k),
                          ),
                          child: Text(
                            stageBadgeText,
                            style: TapText.sans(10.8, height: 14.5, weight: FontWeight.w600, color: stageAccent),
                          ),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          card.displayTitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(titleSize, height: 16.4, weight: FontWeight.w700, color: c.fg),
                        ),
                      ),
                    ],
                  ),
                  Builder(
                    builder: (context) {
                      final codeStyle = TapText.mono(
                        metaSize,
                        height: 15.2,
                        weight: FontWeight.w500,
                        color: c.mutedFg,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
                      final ownerStyle = TapText.sans(metaSize, height: 15.2, color: c.mutedFg);
                      final stStyle = TapText.sans(metaSize, height: 15.2, weight: statusWeight, color: statusColor);
                      var shownStatus = (widget.stretchInRow || widget.compactVertical || widget.compactStatus)
                          ? shortStatus
                          : statusText;

                      // 寬度不足時先讓耗時或「等待 Txx 完成」附註讓位，確保任務編號完整露出且排隊文案不截斷。
                      final cardMaxW = widget.cardMaxWidth;
                      if (durYieldStatus != null && cardMaxW != null && cardMaxW.isFinite) {
                        final innerW = math.max(0.0, cardMaxW - 2 * padH - 2 * borderW);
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

                        final codeW = taskCode != null ? measure(taskCode, codeStyle) : 0.0;
                        final ownerW = ownerLabel == null
                            ? 0.0
                            : math.min(136 * k, (owner != null ? 10.0 * k : 0.0) + measure(ownerLabel, ownerStyle));
                        final gap = 4.5 * k;
                        final prefixW =
                            (taskCode != null ? (codeW + gap) : 0.0) + (ownerLabel != null ? (ownerW + gap) : 0.0);
                        if (prefixW + measure(shownStatus, stStyle) > innerW &&
                            (isQueued || prefixW + measure(durYieldStatus, stStyle) <= innerW)) {
                          shownStatus = durYieldStatus;
                        }
                      }

                      Widget? trailingAction;
                      if (hasHistoryBtn) {
                        trailingAction = _InlineLinkButton(
                          key: ValueKey('flow-chain-toggle:${card.chainRootId}'),
                          label: historyLabel,
                          color: c.mutedFg,
                          compactVertical: true,
                          onTap: widget.onToggleHistory!,
                        );
                      } else if (hasLogBtn) {
                        trailingAction = _InlineLinkButton(
                          label: '查看日志 ›',
                          color: c.destructive,
                          compactVertical: true,
                          onTap: () => widget.onOpenVerify!(n.jobId!),
                        );
                      }

                      // 採用原生支援 IntrinsicHeight 的 Wrap（不使用 LayoutBuilder）：
                      // 任務編號置於成員名稱之前且永不截斷；窄屏或系統字體放大時自動換成小行，零溢出、不縮字。
                      return Wrap(
                        spacing: 4.5 * k,
                        runSpacing: 1.5 * k,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (taskCode != null) Text(taskCode, maxLines: 1, style: codeStyle),
                          if (ownerLabel != null)
                            ConstrainedBox(
                              constraints: BoxConstraints(maxWidth: 136 * k),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                spacing: 3.5 * k,
                                children: [
                                  if (owner != null)
                                    MemberColorDot(
                                      size: 6.5 * k,
                                      isLeader: _isDiagramMemberLeader(
                                        widget.snapshot,
                                        ownerId,
                                        teamSummary: widget.teamSummary,
                                      ),
                                      color: _resolveDiagramMemberColor(
                                        theme,
                                        widget.snapshot,
                                        ownerId,
                                        teamSummary: widget.teamSummary,
                                      ),
                                    ),
                                  Flexible(
                                    child: Text(
                                      ownerLabel,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: ownerStyle,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          Text(shownStatus, maxLines: 1, overflow: TextOverflow.ellipsis, style: stStyle),
                          ?trailingAction,
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 雙列等高容器：先量兩欄自然高度取最大值，再令兩張並行卡高度完全相等。
class _EqualHeightTwoColumnRow extends StatelessWidget {
  const _EqualHeightTwoColumnRow({required this.gap, required this.left, required this.right});

  final double gap;
  final Widget left;
  final Widget right;

  @override
  Widget build(BuildContext context) {
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: left),
          SizedBox(width: gap),
          Expanded(child: right),
        ],
      ),
    );
  }
}

/// 3..10+ 項同時進行分組框（場景 `d`）：桌面與手機預設按雙列等高網格排布（系統字體大幅放大時退回單列），零水平溢出。
class _MultiParallelGroupBox extends StatelessWidget {
  const _MultiParallelGroupBox({
    required this.cards,
    required this.mobile,
    this.twoColumns = true,
    this.dense = false,
    required this.buildCard,
  });

  final List<FlowProjectedCard> cards;
  final bool mobile;
  final bool twoColumns;
  final bool dense;
  final Widget Function(FlowProjectedCard card) buildCard;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final owners = {
      for (final card in cards)
        if (card.displayOwnerId != null) card.displayOwnerId!,
    };
    final stageText = cards.isNotEmpty ? flowStageLabel(cards.first.displayStage) : '开发';
    final padH = mobile ? 6.5 : (dense ? 10.0 : 11.0);
    final padV = mobile ? 6.0 : (dense ? 8.0 : 11.0);
    final rowGap = mobile ? 4.5 : (dense ? 5.5 : 8.0);
    final colGap = (mobile ? 6.0 : 10.0) * k;

    return Container(
      key: const ValueKey('flow-multi-parallel-box'),
      padding: EdgeInsets.fromLTRB(padH * k, padV * k, padH * k, padV * k),
      decoration: BoxDecoration(
        color: mix(c.fg, theme.dark ? 0.035 : 0.018, c.panelBg, space: MixSpace.srgb),
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: rowGap * k,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  formatFlowParallelGroupLabel(cards.map((c) => c.primary), stagePrefix: stageText),
                  style: TapText.sans(mobile ? 11.6 : 12.0, weight: FontWeight.w700, color: c.fg),
                ),
              ),
              if (owners.isNotEmpty) Text('${owners.length} 位成员并行', style: TapText.sans(11.2, color: c.mutedFg)),
            ],
          ),
          if (!twoColumns)
            for (final card in cards) buildCard(card)
          else
            for (var i = 0; i < cards.length; i += 2)
              i + 1 < cards.length
                  ? _EqualHeightTwoColumnRow(gap: colGap, left: buildCard(cards[i]), right: buildCard(cards[i + 1]))
                  : buildCard(cards[i]),
        ],
      ),
    );
  }
}

class _FoldedCompletedPrefixBar extends StatelessWidget {
  const _FoldedCompletedPrefixBar({
    required this.block,
    this.selected,
    this.reqRow,
    this.mobile = false,
    this.utcOffsetMinutes,
    required this.onToggle,
  });

  final FlowFoldedPrefixBlock block;
  final FlowDiagramSelected? selected;
  final FlowDiagramRequirementRow? reqRow;
  final bool mobile;
  final int? utcOffsetMinutes;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final spanText = block.spanDurationMs != null
        ? (block.spanDurationMs! < 60000 ? '共不到 1 分钟' : '共 ${formatFlowDuration(block.spanDurationMs!)}')
        : null;
    final rangeText = (block.startAt != null && block.endAt != null)
        ? '${formatFlowClock(block.startAt!, utcOffsetMinutes: utcOffsetMinutes)}–${formatFlowClock(block.endAt!, utcOffsetMinutes: utcOffsetMinutes)}'
        : null;

    // 任務數一律只算任務（當全部已完成任務都位於此收合帶時對齊 `reqRow.doneCount`，否則取收合帶內已完成任務數）。
    final totalDoneTasksInSelected =
        selected?.nodes.where((n) => n.kind == 'task' && n.isCompletedCleanly).length ?? block.taskCount;
    final displayTaskCount = (reqRow != null && reqRow!.doneCount > 0 && block.taskCount >= totalDoneTasksInSelected)
        ? reqRow!.doneCount
        : block.taskCount;
    final headlineText = displayTaskCount > 0
        ? '✓ 已完成 ${block.stageCount} 个阶段 · $displayTaskCount 项任务'
        : '✓ 已完成 ${block.stageCount} 个阶段';

    return Container(
      key: const ValueKey('flow-folded-prefix-bar'),
      padding: EdgeInsets.fromLTRB(
        (mobile ? 9.5 : 12) * k,
        (mobile ? 5.5 : 7.5) * k,
        (mobile ? 8.5 : 10) * k,
        (mobile ? 5.5 : 7.5) * k,
      ),
      decoration: BoxDecoration(
        color: mix(c.success, theme.dark ? 0.11 : 0.065, c.panelBg, space: MixSpace.srgb),
        border: Border.all(
          color: mix(c.success, 0.35, c.border, space: MixSpace.srgb),
          width: k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2.5 * k,
              children: [
                Wrap(
                  spacing: 8 * k,
                  runSpacing: 2 * k,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      headlineText,
                      style: TapText.sans(12.2, weight: FontWeight.w700, color: c.success),
                    ),
                    if (rangeText != null || spanText != null)
                      Text([?rangeText, ?spanText].join(' · '), style: TapText.sans(11.2, color: c.mutedFg)),
                  ],
                ),
                Text(
                  block.stageSummary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.3, color: c.fg2),
                ),
              ],
            ),
          ),
          TapButton(
            key: const ValueKey('flow-folded-prefix-toggle'),
            label: block.expanded ? '收起' : '展开',
            small: true,
            onPressed: onToggle,
          ),
        ],
      ),
    );
  }
}

class _ResolvedGatePill extends StatelessWidget {
  const _ResolvedGatePill({required this.node, this.utcOffsetMinutes});

  final FlowDiagramNode node;
  final int? utcOffsetMinutes;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final res = node.resolution;
    final clockStr = node.endedAt != null ? formatFlowClock(node.endedAt!, utcOffsetMinutes: utcOffsetMinutes) : null;
    final actionText = res?.label ?? '已确认';
    final text = [
      '✓ ${node.title}：${[?clockStr, actionText].join(' ')}',
      if (res?.comment != null) res!.comment!,
    ].join(' · ');

    return Center(
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: 4 * k),
        decoration: BoxDecoration(
          color: mix(c.success, theme.dark ? 0.12 : 0.075, c.panelBg, space: MixSpace.srgb),
          border: Border.all(
            color: mix(c.success, 0.32, c.border, space: MixSpace.srgb),
            width: k,
          ),
          borderRadius: BorderRadius.circular(TapSizes.radiusPill),
        ),
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TapText.sans(11.4, weight: FontWeight.w600, color: c.success),
        ),
      ),
    );
  }
}

class _CancelledGatePill extends StatelessWidget {
  const _CancelledGatePill({required this.node, this.utcOffsetMinutes});

  final FlowDiagramNode node;
  final int? utcOffsetMinutes;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final clockStr = node.endedAt != null ? formatFlowClock(node.endedAt!, utcOffsetMinutes: utcOffsetMinutes) : null;
    final text = '${node.title}：${[?clockStr, '已取消'].join(' ')}';

    return Center(
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: 4 * k),
        decoration: BoxDecoration(
          color: mix(c.fg, 0.04, c.panelBg, space: MixSpace.srgb),
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusPill),
        ),
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TapText.sans(11.4, weight: FontWeight.w500, color: c.mutedFg),
        ),
      ),
    );
  }
}

class _GeneralSharedWaitCard extends StatelessWidget {
  const _GeneralSharedWaitCard({
    required this.wait,
    required this.asOf,
    required this.controller,
    required this.leaderControlAvailable,
    this.onTakeLeaderControl,
    this.onControlDenied,
  });

  final FlowDiagramNode wait;
  final int asOf;
  final TeamFlowDiagramController controller;
  final bool leaderControlAvailable;
  final VoidCallback? onTakeLeaderControl;
  final ValueChanged<ApiError>? onControlDenied;

  @override
  Widget build(BuildContext context) {
    if (wait.options.isEmpty || wait.waitId == null) {
      return _ReadOnlyWaitStatusCard(node: wait, asOf: asOf);
    }
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final durMs = flowNodeElapsedMs(wait, asOf: asOf);
    final busy = controller.isResolvingWait;
    final disabled = busy || controller.actionsDisabled || !leaderControlAvailable;

    return Container(
      key: ValueKey('flow-general-wait-card:${wait.waitId}'),
      padding: EdgeInsets.all(12 * k),
      decoration: BoxDecoration(
        color: mix(c.warning, theme.dark ? 0.08 : 0.05, c.panelBg, space: MixSpace.srgb),
        border: Border.all(
          color: mix(c.warning, 0.45, c.border, space: MixSpace.srgb),
          width: k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Column(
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
                  wait.title,
                  style: TapText.sans(
                    12.5,
                    weight: FontWeight.w700,
                    color: mix(c.warning, 0.88, c.fg, space: MixSpace.srgb),
                  ),
                ),
              ),
              if (durMs != null) Text(formatFlowWaitElapsed(durMs), style: TapText.sans(11.4, color: c.mutedFg)),
            ],
          ),
          if (wait.result != null)
            Text(cleanFlowInlineText(wait.result!), style: TapText.sans(11.8, height: 17.2, color: c.fg2)),
          Wrap(
            spacing: 8 * k,
            runSpacing: 6 * k,
            alignment: WrapAlignment.end,
            children: [
              if (!leaderControlAvailable && onTakeLeaderControl != null)
                TapButton(label: '切换到这台', small: true, onPressed: onTakeLeaderControl),
              for (var i = 0; i < wait.options.length; i++)
                _FlowActionBtn(
                  label: wait.options[i].label,
                  primary: i == 0,
                  disabled: disabled,
                  busy: busy && controller.resolvingOptionId == wait.options[i].id,
                  onTap: () => unawaited(
                    controller.resolveGateWait(wait: wait, option: wait.options[i], onControlDenied: onControlDenied),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ReadOnlyWaitStatusCard extends StatelessWidget {
  const _ReadOnlyWaitStatusCard({required this.node, required this.asOf});

  final FlowDiagramNode node;
  final int asOf;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final durMs = flowNodeElapsedMs(node, asOf: asOf);
    return Container(
      key: const ValueKey('flow-gate-readonly-card'),
      padding: EdgeInsets.all(12 * k),
      decoration: BoxDecoration(
        color: mix(c.warning, theme.dark ? 0.08 : 0.05, c.panelBg, space: MixSpace.srgb),
        border: Border.all(
          color: mix(c.warning, 0.45, c.border, space: MixSpace.srgb),
          width: k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Row(
        children: [
          Container(
            width: 7 * k,
            height: 7 * k,
            decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
          ),
          SizedBox(width: 6 * k),
          Expanded(
            child: Text(
              node.gateType == 'plan' ? '方案确认：${node.title}' : node.title,
              style: TapText.sans(
                12.5,
                weight: FontWeight.w700,
                color: mix(c.warning, 0.88, c.fg, space: MixSpace.srgb),
              ),
            ),
          ),
          if (durMs != null) Text(formatFlowWaitElapsed(durMs), style: TapText.sans(11.4, color: c.mutedFg)),
        ],
      ),
    );
  }
}

class _DesktopPlanGateCard extends StatefulWidget {
  const _DesktopPlanGateCard({
    required this.wait,
    required this.asOf,
    required this.controller,
    required this.commentController,
    required this.leaderControlAvailable,
    this.onTakeLeaderControl,
    this.onControlDenied,
  });

  final FlowDiagramNode wait;
  final int asOf;
  final TeamFlowDiagramController controller;
  final TextEditingController commentController;
  final bool leaderControlAvailable;
  final VoidCallback? onTakeLeaderControl;
  final ValueChanged<ApiError>? onControlDenied;

  @override
  State<_DesktopPlanGateCard> createState() => _DesktopPlanGateCardState();
}

class _DesktopPlanGateCardState extends State<_DesktopPlanGateCard> {
  final _commentFocus = FocusNode();
  String? _localError;

  @override
  void dispose() {
    _commentFocus.dispose();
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
      comment: widget.commentController.text,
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
      comment: widget.commentController.text,
      onControlDenied: widget.onControlDenied,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.controller.gatesSupported) {
      return _ReadOnlyWaitStatusCard(node: widget.wait, asOf: widget.asOf);
    }
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final durMs = flowNodeElapsedMs(widget.wait, asOf: widget.asOf);
    final approveOpt = _optionAt(0, 'o1', '批准方案');
    final returnOpt = _optionAt(1, 'o2', '附意见退回');
    final busy = widget.controller.isResolvingWait;
    final disabled = busy || widget.controller.actionsDisabled || !widget.leaderControlAvailable;
    final titleColor = mix(c.warning, theme.dark ? 0.92 : 0.85, c.fg, space: MixSpace.srgb);

    return Container(
      key: const ValueKey('flow-plan-gate-card'),
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: mix(c.warning, theme.dark ? 0.08 : 0.048, c.panelBg, space: MixSpace.srgb),
        border: Border.all(
          color: mix(c.warning, 0.48, c.border, space: MixSpace.srgb),
          width: 1.2 * k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 9 * k,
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
                  '方案确认：${widget.wait.title}',
                  style: TapText.sans(13.2, weight: FontWeight.w700, color: titleColor),
                ),
              ),
              if (durMs != null) Text(formatFlowWaitElapsed(durMs), style: TapText.sans(11.4, color: c.mutedFg)),
            ],
          ),
          Semantics(
            label: '退回意见',
            textField: true,
            child: FieldBox(
              key: const ValueKey('plan-gate-comment-input'),
              controller: widget.commentController,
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
            valueListenable: widget.commentController,
            builder: (context, commentValue, _) {
              final commentEmpty = TeamFlowDiagramController.normalizeGateComment(commentValue.text).isEmpty;
              return Row(
                mainAxisAlignment: MainAxisAlignment.end,
                spacing: 8 * k,
                children: [
                  if (!widget.leaderControlAvailable && widget.onTakeLeaderControl != null)
                    TapButton(label: '切换到这台', small: true, onPressed: widget.onTakeLeaderControl),
                  const Spacer(),
                  _FlowActionBtn(
                    key: const ValueKey('plan-gate-return-btn'),
                    label: returnOpt.label,
                    primary: false,
                    disabled: disabled || commentEmpty,
                    busy: busy && widget.controller.resolvingOptionId == returnOpt.id,
                    onTap: () => unawaited(_submit(returnOpt)),
                  ),
                  _FlowActionBtn(
                    key: const ValueKey('plan-gate-approve-btn'),
                    label: '✓ ${approveOpt.label}',
                    semanticsLabel: approveOpt.label,
                    primary: true,
                    disabled: disabled,
                    busy: busy && widget.controller.resolvingOptionId == approveOpt.id,
                    onTap: () => unawaited(_submit(approveOpt)),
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

class _MobileEmbeddedPlanDocCard extends StatelessWidget {
  const _MobileEmbeddedPlanDocCard({required this.document, required this.onOpenFull});

  final FlowPlanDocument document;
  final VoidCallback onOpenFull;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    return Container(
      key: const ValueKey('flow-mobile-plan-doc-card'),
      padding: EdgeInsets.all(12 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '方案正文 · ${document.name}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.6, weight: FontWeight.w700, color: c.fg),
                ),
              ),
              _InlineLinkButton(key: const ValueKey('flow-mobile-plan-full-btn'), label: '全屏阅读 ›', onTap: onOpenFull),
            ],
          ),
          _SafePlanMarkdownBody(markdown: document.markdown),
        ],
      ),
    );
  }
}

/// 連續退回達上限（如第 3 次退回）的決定卡：
/// - 逐條列出 `wait.returns` 的短因（右欄不重複前兩次）；
/// - 三個選項的標題與按鈕合一（不在同一行重複寫兩次「再试一次」），不含「上限 3 次」等內部說明字樣；
/// - 沒有 `teamFlowGates` 能力時只顯示退回摘要與等待狀態，不畫決定按鈕。
class _ReworkDecisionGateCard extends StatefulWidget {
  const _ReworkDecisionGateCard({
    required this.snapshot,
    required this.selected,
    required this.wait,
    required this.controller,
    this.teamSummary,
    this.mobile = false,
    required this.leaderControlAvailable,
    this.onTakeLeaderControl,
    this.onControlDenied,
    this.selectedCandidateId,
    required this.pickerExpanded,
    required this.onTogglePicker,
    required this.onPickCandidate,
  });

  final FlowDiagramSnapshot snapshot;
  final FlowDiagramSelected selected;
  final FlowDiagramNode wait;
  final TeamFlowDiagramController controller;
  final TeamSummary? teamSummary;
  final bool mobile;
  final bool leaderControlAvailable;
  final VoidCallback? onTakeLeaderControl;
  final ValueChanged<ApiError>? onControlDenied;
  final String? selectedCandidateId;
  final bool pickerExpanded;
  final VoidCallback onTogglePicker;
  final ValueChanged<String> onPickCandidate;

  @override
  State<_ReworkDecisionGateCard> createState() => _ReworkDecisionGateCardState();
}

class _ReworkDecisionGateCardState extends State<_ReworkDecisionGateCard> {
  String? _localError;

  FlowDiagramWaitOption _optionAt(int index, String fallbackId, String fallbackLabel) {
    for (final opt in widget.wait.options) {
      if (opt.id == fallbackId) return opt;
    }
    if (index < widget.wait.options.length) return widget.wait.options[index];
    return FlowDiagramWaitOption(id: fallbackId, label: fallbackLabel);
  }

  Future<void> _submit(FlowDiagramWaitOption opt, {String? memberId}) async {
    final err = TeamFlowDiagramController.validateGateSubmission(
      wait: widget.wait,
      optionId: opt.id,
      memberId: memberId,
    );
    if (err != null) {
      setState(() => _localError = err);
      return;
    }
    setState(() => _localError = null);
    await widget.controller.resolveGateWait(
      wait: widget.wait,
      option: opt,
      memberId: memberId,
      onControlDenied: widget.onControlDenied,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final nodeMap = widget.selected.nodeById;
    final memberMap = widget.snapshot.memberById;

    final targetNode = widget.wait.target != null ? nodeMap[widget.wait.target!] : null;
    final targetOwnerName = targetNode?.ownerId != null ? (memberMap[targetNode!.ownerId!]?.name ?? '原成员') : '原成员';
    final nextRound = (targetNode?.round ?? widget.wait.returns.length) + 1;

    final returnNodes = [for (final rid in widget.wait.returns) ?nodeMap[rid]];

    final candidates = [
      for (final cid in widget.wait.candidateIds)
        if (memberMap[cid] case final m?) m else FlowDiagramMember(id: cid, name: cid, agent: 'claude'),
    ];

    final optRetry = _optionAt(0, 'o1', '再试一次');
    final optReassign = _optionAt(1, 'o2', '换人做');
    final optPause = _optionAt(2, 'o3', '先停下');
    final busy = widget.controller.isResolvingWait;
    final disabled = busy || widget.controller.actionsDisabled || !widget.leaderControlAvailable;
    final titleColor = mix(c.warning, theme.dark ? 0.92 : 0.85, c.fg, space: MixSpace.srgb);

    return Container(
      key: const ValueKey('flow-rework-gate-card'),
      padding: EdgeInsets.all((widget.mobile ? 8.5 : 11.5) * k),
      decoration: BoxDecoration(
        color: mix(c.warning, theme.dark ? 0.08 : 0.048, c.panelBg, space: MixSpace.srgb),
        border: Border.all(
          color: mix(c.warning, 0.48, c.border, space: MixSpace.srgb),
          width: 1.2 * k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: (widget.mobile ? 5.0 : 7.5) * k,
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
                  '${widget.wait.title} · 等你决定',
                  style: TapText.sans(widget.mobile ? 12.4 : 12.8, weight: FontWeight.w700, color: titleColor),
                ),
              ),
              if (!widget.leaderControlAvailable && widget.onTakeLeaderControl != null)
                TapButton(label: '切换到这台', small: true, onPressed: widget.onTakeLeaderControl),
            ],
          ),
          if (returnNodes.isNotEmpty)
            Container(
              padding: EdgeInsets.symmetric(
                horizontal: (widget.mobile ? 8.0 : 9.0) * k,
                vertical: (widget.mobile ? 5.0 : 7.5) * k,
              ),
              decoration: BoxDecoration(
                color: c.panelBg,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: (widget.mobile ? 2.0 : 3.0) * k,
                children: [
                  for (var i = 0; i < returnNodes.length; i++)
                    () {
                      final rn = returnNodes[i];
                      final isLatest = i == returnNodes.length - 1;
                      final must = rn.counts?.must ?? 0;
                      final head = '第 ${i + 1} 次退回${must > 0 ? '（必改 $must 项）' : ''}';
                      final cleanReason = rn.reason == null ? null : cleanFlowInlineText(rn.reason!);
                      final line = (cleanReason != null && cleanReason.isNotEmpty) ? '$head：$cleanReason' : head;
                      return Text(
                        line,
                        maxLines: widget.mobile ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(
                          widget.mobile ? 11.3 : 11.6,
                          height: widget.mobile ? 15.5 : 16.5,
                          weight: isLatest ? FontWeight.w600 : FontWeight.w400,
                          color: isLatest ? c.destructive : c.fg2,
                        ),
                      );
                    }(),
                ],
              ),
            ),
          if (widget.controller.gatesSupported) ...[
            _UnifiedDecisionOptionRow(
              buttonKey: const ValueKey('rework-gate-retry-btn'),
              buttonLabel: optRetry.label,
              description: '继续交由$targetOwnerName按最新审查意见执行第 $nextRound 轮修改',
              primary: true,
              disabled: disabled,
              busy: busy && widget.controller.resolvingOptionId == optRetry.id,
              compact: widget.mobile,
              onTap: () => unawaited(_submit(optRetry)),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: (widget.mobile ? 4.5 : 6.0) * k,
              children: [
                _UnifiedDecisionOptionRow(
                  buttonKey: const ValueKey('rework-gate-reassign-toggle'),
                  buttonLabel: '${optReassign.label} ▾',
                  semanticsLabel: optReassign.label,
                  description: '保留当前代码分支与审查记录，改派其他成员接手',
                  primary: false,
                  disabled: disabled,
                  busy: false,
                  compact: widget.mobile,
                  onTap: widget.onTogglePicker,
                ),
                if (widget.pickerExpanded)
                  Container(
                    key: const ValueKey('rework-gate-candidate-picker'),
                    padding: EdgeInsets.all(10 * k),
                    decoration: BoxDecoration(
                      color: c.panelBg,
                      border: Border.all(color: c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 8 * k,
                      children: [
                        Text(
                          '选择接手成员',
                          style: TapText.sans(11.4, weight: FontWeight.w600, color: c.mutedFg),
                        ),
                        Wrap(
                          spacing: 6 * k,
                          runSpacing: 6 * k,
                          children: [
                            for (final cand in candidates)
                              _CandidateMemberChip(
                                key: ValueKey('rework-candidate:${cand.id}'),
                                member: cand,
                                snapshot: widget.snapshot,
                                teamSummary: widget.teamSummary,
                                selected: widget.selectedCandidateId == cand.id,
                                onTap: () {
                                  if (_localError != null) setState(() => _localError = null);
                                  widget.onPickCandidate(cand.id);
                                },
                              ),
                          ],
                        ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            _FlowActionBtn(
                              key: const ValueKey('rework-gate-reassign-submit'),
                              label: '确认改派',
                              primary: true,
                              disabled: disabled || widget.selectedCandidateId == null,
                              busy: busy && widget.controller.resolvingOptionId == optReassign.id,
                              onTap: () => unawaited(_submit(optReassign, memberId: widget.selectedCandidateId)),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
              ],
            ),
            _UnifiedDecisionOptionRow(
              buttonKey: const ValueKey('rework-gate-pause-btn'),
              buttonLabel: optPause.label,
              description: '暂停此项任务不再继续返工，保留代码现场',
              primary: false,
              disabled: disabled,
              busy: busy && widget.controller.resolvingOptionId == optPause.id,
              compact: widget.mobile,
              onTap: () => unawaited(_submit(optPause)),
            ),
            if (_localError != null) Text(_localError!, style: TapText.sans(11.5, color: c.destructive)),
          ],
        ],
      ),
    );
  }
}

/// 標題與按鈕合一的決定選項列：左側即動作按鈕，右側一句說明結果，不再重複寫兩次選項名稱。
class _UnifiedDecisionOptionRow extends StatelessWidget {
  const _UnifiedDecisionOptionRow({
    this.buttonKey,
    required this.buttonLabel,
    this.semanticsLabel,
    required this.description,
    required this.primary,
    required this.disabled,
    required this.busy,
    this.compact = false,
    required this.onTap,
  });

  final Key? buttonKey;
  final String buttonLabel;
  final String? semanticsLabel;
  final String description;
  final bool primary;
  final bool disabled;
  final bool busy;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    return Container(
      padding: EdgeInsets.symmetric(horizontal: (compact ? 7.5 : 9.0) * k, vertical: (compact ? 3.5 : 5.0) * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Row(
        spacing: (compact ? 8.0 : 10.0) * k,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(minWidth: (compact ? 86 : 92) * k),
            child: _FlowActionBtn(
              key: buttonKey,
              label: buttonLabel,
              semanticsLabel: semanticsLabel ?? buttonLabel,
              primary: primary,
              disabled: disabled,
              busy: busy,
              compact: true,
              onTap: onTap,
            ),
          ),
          Expanded(
            child: Text(description, style: TapText.sans(11.3, height: 15.6, color: c.fg2)),
          ),
        ],
      ),
    );
  }
}

class _CandidateMemberChip extends StatelessWidget {
  const _CandidateMemberChip({
    super.key,
    required this.member,
    required this.snapshot,
    this.teamSummary,
    required this.selected,
    required this.onTap,
  });

  final FlowDiagramMember member;
  final FlowDiagramSnapshot snapshot;
  final TeamSummary? teamSummary;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);

    return TouchHitPad(
      minWidth: 44,
      minHeight: 34,
      enabled: touch,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusPill,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          selected: selected,
          label: member.name,
          onTap: onTap,
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 5 * k),
              decoration: BoxDecoration(
                color: selected ? mix(c.brand, theme.dark ? 0.24 : 0.14, c.panelBg, space: MixSpace.srgb) : c.panelBg,
                border: Border.all(color: selected ? c.brand : c.border, width: (selected ? 1.6 : 1.0) * k),
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5 * k,
                children: [
                  if (selected) TapIconView(TapIcon.check, size: 11.5 * k, color: c.brand),
                  MemberColorDot(
                    size: 6.5 * k,
                    isLeader: _isDiagramMemberLeader(snapshot, member.id, teamSummary: teamSummary),
                    color: _resolveDiagramMemberColor(theme, snapshot, member.id, teamSummary: teamSummary),
                  ),
                  Text(
                    member.name,
                    style: TapText.sans(
                      11.8,
                      weight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? c.brand : c.fg,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PlannedStepsHintBox extends StatelessWidget {
  const _PlannedStepsHintBox({required this.steps, this.compact = false});

  final List<FlowDiagramNode> steps;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final titles = [for (final s in steps) s.title].join(' → ');
    final badge = steps.length > 1 ? '下一步 · 预设 ${steps.length} 项' : '下一步 · ${flowStageLabel(steps.first.stage)}';
    return _DashedOutlineBox(
      compact: compact,
      child: Row(
        spacing: (compact ? 6.5 : 8.0) * k,
        children: [
          Container(
            padding: EdgeInsets.symmetric(horizontal: (compact ? 5.0 : 6.0) * k, vertical: 1.5 * k),
            decoration: BoxDecoration(
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(4 * k),
            ),
            child: Text(
              badge,
              style: TapText.sans(10.8, weight: FontWeight.w600, color: c.mutedFg),
            ),
          ),
          Expanded(
            child: Text(
              titles,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(compact ? 11.8 : 12.2, weight: FontWeight.w600, color: c.fg),
            ),
          ),
          if (!compact) Text('尚未开始', style: TapText.sans(11.2, color: c.mutedFg)),
        ],
      ),
    );
  }
}

class _NextStepHintBox extends StatelessWidget {
  const _NextStepHintBox({required this.nextText, required this.waitingPlanApproval, this.compact = false});

  final String nextText;
  final bool waitingPlanApproval;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    String badge = '下一步';
    String title = nextText;
    final colonIdx = nextText.indexOf('：');
    if (colonIdx > 0 && colonIdx <= 6) {
      badge = '下一步 · ${nextText.substring(0, colonIdx)}';
      title = nextText.substring(colonIdx + 1).trim();
    }
    return _DashedOutlineBox(
      compact: compact,
      child: Row(
        spacing: (compact ? 6.5 : 8.0) * k,
        children: [
          Container(
            padding: EdgeInsets.symmetric(horizontal: (compact ? 5.0 : 6.0) * k, vertical: 1.5 * k),
            decoration: BoxDecoration(
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(4 * k),
            ),
            child: Text(
              badge,
              style: TapText.sans(10.8, weight: FontWeight.w600, color: c.mutedFg),
            ),
          ),
          Expanded(
            child: Text(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(compact ? 11.8 : 12.2, weight: FontWeight.w600, color: c.fg),
            ),
          ),
          if (!compact || waitingPlanApproval)
            Text(waitingPlanApproval ? '等待确认' : '尚未开始', style: TapText.sans(11.2, color: c.mutedFg)),
        ],
      ),
    );
  }
}

class _EndedTerminalBadge extends StatelessWidget {
  const _EndedTerminalBadge({required this.status, this.finishedAt, this.utcOffsetMinutes});

  final String status;
  final int? finishedAt;
  final int? utcOffsetMinutes;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final clockStr = finishedAt != null ? formatFlowClock(finishedAt!, utcOffsetMinutes: utcOffsetMinutes) : null;
    final label = status == 'done' ? '✓ 需求已完成' : '需求已关闭';
    return Center(
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 4 * k),
        decoration: BoxDecoration(
          color: mix(c.fg, 0.05, c.panelBg, space: MixSpace.srgb),
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusPill),
        ),
        child: Text(
          [label, ?clockStr].join(' · '),
          style: TapText.sans(11.5, weight: FontWeight.w600, color: status == 'done' ? c.success : c.mutedFg),
        ),
      ),
    );
  }
}

// ── 待處理前序「起点与方案」單行收合條、額度免操作說明與手機端返工合併卡 ──

class _CollapsedOriginAndPlanBar extends StatelessWidget {
  const _CollapsedOriginAndPlanBar({
    required this.snapshot,
    this.teamSummary,
    required this.cards,
    required this.mobile,
    this.utcOffsetMinutes,
    required this.onExpand,
  });

  final FlowDiagramSnapshot snapshot;
  final TeamSummary? teamSummary;
  final List<FlowProjectedCard> cards;
  final bool mobile;
  final int? utcOffsetMinutes;
  final VoidCallback onExpand;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);

    FlowProjectedCard? planCard;
    FlowDiagramNode? resolvedPlanWait;
    for (final card in cards) {
      if (planCard == null && card.primary.kind != 'wait') {
        planCard = card;
      }
      if (card.primary.isResolvedWait && card.primary.gateType == 'plan') {
        resolvedPlanWait = card.primary;
      }
    }

    final ownerId = planCard?.displayOwnerId;
    final owner = ownerId != null ? snapshot.memberById[ownerId] : null;
    final durMs = planCard != null ? flowNodeElapsedMs(planCard.primary, asOf: snapshot.asOf) : null;
    final durText = durMs != null ? formatFlowDuration(durMs) : null;
    final approvedClock = resolvedPlanWait?.endedAt != null
        ? formatFlowClock(resolvedPlanWait!.endedAt!, utcOffsetMinutes: utcOffsetMinutes)
        : null;

    final leftTitle = mobile ? '起点与方案' : (planCard != null ? '起点与方案：${planCard.displayTitle}' : '起点与前序已完成');
    final ownerDurMeta = [if (owner != null) owner.name, ?durText].join(' · ');
    final rightApproved = resolvedPlanWait != null
        ? '✓ ${[?approvedClock, mobile ? '已批准' : '方案已批准'].join(' ')}'
        : '✓ 已完成 ${cards.length} 项';

    return FocusTap(
      onTap: onExpand,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        button: true,
        expanded: false,
        label: '$leftTitle${ownerDurMeta.isNotEmpty ? '，$ownerDurMeta' : ''}，$rightApproved，点击展开',
        onTap: onExpand,
        excludeSemantics: true,
        child: NoSelectTap(
          key: const ValueKey('flow-collapsed-pregate-bar'),
          behavior: HitTestBehavior.opaque,
          onTap: onExpand,
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: 6.5 * k),
            decoration: BoxDecoration(
              color: mix(c.fg, theme.dark ? 0.04 : 0.025, c.panelBg, space: MixSpace.srgb),
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Row(
              spacing: 8 * k,
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          leftTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(11.6, weight: FontWeight.w600, color: c.fg),
                        ),
                      ),
                      if (ownerDurMeta.isNotEmpty) ...[
                        Text('（', style: TapText.sans(11.3, color: c.mutedFg)),
                        if (owner != null) ...[
                          MemberColorDot(
                            size: 6.5 * k,
                            isLeader: _isDiagramMemberLeader(snapshot, ownerId, teamSummary: teamSummary),
                            color: _resolveDiagramMemberColor(theme, snapshot, ownerId, teamSummary: teamSummary),
                          ),
                          SizedBox(width: 3.5 * k),
                        ],
                        Flexible(
                          child: Text(
                            '$ownerDurMeta）',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(11.3, color: c.mutedFg),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                Text(
                  rightApproved,
                  style: TapText.sans(11.3, weight: FontWeight.w600, color: c.success),
                ),
                TapIconView(TapIcon.chevronDown, size: 12 * k, color: c.mutedFg),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _QuotaNoActionNoteBox extends StatelessWidget {
  const _QuotaNoActionNoteBox({required this.node, this.compact = false});

  final FlowDiagramNode node;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final text = node.quota?.autoResume == true
        ? (compact ? '无需你操作，重置后自动接续' : '无需你操作：额度重置后将自动接续当前进度。')
        : '无需你操作，等待额度恢复';

    return Container(
      key: ValueKey('flow-quota-note:${node.id}'),
      padding: EdgeInsets.symmetric(horizontal: (compact ? 7.5 : 10.0) * k, vertical: (compact ? 4.5 : 7.0) * k),
      decoration: BoxDecoration(
        color: mix(_quotaAccent(theme), theme.dark ? 0.08 : 0.045, c.panelBg, space: MixSpace.srgb),
        border: Border.all(color: _quotaBorder(theme), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Text(text, style: TapText.sans(11.0, height: 15.2, color: c.mutedFg)),
    );
  }
}

// ── 連接線與虛線框繪製 ──

class _VerticalTailLine extends StatelessWidget {
  const _VerticalTailLine({required this.dashed});

  final bool dashed;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lineCol = mix(c.fg, 0.18, c.border, space: MixSpace.srgb);
    return CustomPaint(
      painter: _VerticalTailLinePainter(color: lineCol, strokeWidth: 1.15 * k, dashed: dashed),
    );
  }
}

class _VerticalTailLinePainter extends CustomPainter {
  const _VerticalTailLinePainter({required this.color, required this.strokeWidth, required this.dashed});

  final Color color;
  final double strokeWidth;
  final bool dashed;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.height <= 0.5) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    final cx = size.width * 0.5;
    if (!dashed) {
      canvas.drawLine(Offset(cx, 0), Offset(cx, size.height), paint);
      return;
    }
    var y = 0.0;
    while (y < size.height) {
      canvas.drawLine(Offset(cx, y), Offset(cx, math.min(y + 3.6, size.height)), paint);
      y += 6.6;
    }
  }

  @override
  bool shouldRepaint(_VerticalTailLinePainter old) =>
      old.color != color || old.strokeWidth != strokeWidth || old.dashed != dashed;
}

class _VerticalFlowArrow extends StatelessWidget {
  const _VerticalFlowArrow({this.dashed = false, this.compact = false});

  final bool dashed;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final h = (mobile ? (compact ? 11.0 : 13.0) : (compact ? 14.0 : 18.0)) * k;
    final lineCol = mix(c.fg, 0.16, c.border, space: MixSpace.srgb);
    return SizedBox(
      height: h,
      child: Center(
        child: CustomPaint(
          size: Size(10 * k, h),
          painter: _VerticalArrowPainter(color: lineCol, strokeWidth: 1.15 * k, dashed: dashed),
        ),
      ),
    );
  }
}

/// 桌面端與手機端寬度充裕時，在相鄰兩張單列卡片（例如「开发 · 第 2 轮」與「审查」）右側畫虛線退回回路並標註「退回 N 次」「已修复」。
class _SideReturnLoopPair extends StatelessWidget {
  const _SideReturnLoopPair({
    required this.upper,
    required this.lower,
    required this.annotation,
    required this.gutterWidth,
    this.compact = false,
  });

  final Widget upper;
  final Widget lower;
  final FlowReturnLoopAnnotation annotation;
  final double gutterWidth;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lineColor = annotation.resolved ? mix(c.fg, 0.28, c.border, space: MixSpace.srgb) : c.destructive;
    final countColor = annotation.resolved ? c.mutedFg : c.destructive;
    final vInset = (compact ? 22.0 : 34.0) * k;

    return Stack(
      key: const ValueKey('flow-side-return-loop'),
      clipBehavior: Clip.none,
      children: [
        Padding(
          padding: EdgeInsets.only(right: gutterWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              upper,
              _VerticalFlowArrow(compact: compact),
              lower,
            ],
          ),
        ),
        Positioned(
          top: vInset,
          bottom: vInset,
          right: 0,
          width: gutterWidth,
          child: Row(
            children: [
              SizedBox(
                width: (compact ? 12.5 : 15.0) * k,
                height: double.infinity,
                child: CustomPaint(
                  painter: _ReturnLoopPainter(color: lineColor, strokeWidth: 1.15 * k),
                ),
              ),
              SizedBox(width: (compact ? 3.5 : 4.0) * k),
              Expanded(
                child: Semantics(
                  container: true,
                  label: annotation.resolved ? '退回 ${annotation.returnCount} 次，已修复' : '退回 ${annotation.returnCount} 次',
                  excludeSemantics: true,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '退回 ${annotation.returnCount} 次',
                        maxLines: 1,
                        style: TapText.sans(10.8, height: 14.4, weight: FontWeight.w500, color: countColor),
                      ),
                      if (annotation.resolved)
                        Text('已修复', maxLines: 1, style: TapText.sans(10.8, height: 14.4, color: c.mutedFg)),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 窄視窗與手機端：在兩張卡片之間的垂直連接線上顯示「退回 N 次 · 已修复」小標籤（次要文字色，不用紅色）。
class _InlineReturnConnectorArrow extends StatelessWidget {
  const _InlineReturnConnectorArrow({required this.annotation});

  final FlowReturnLoopAnnotation annotation;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lineCol = mix(c.fg, 0.16, c.border, space: MixSpace.srgb);
    final text = annotation.resolved ? '退回 ${annotation.returnCount} 次 · 已修复' : '退回 ${annotation.returnCount} 次';
    final fg = annotation.resolved ? c.mutedFg : c.destructive;

    return SizedBox(
      key: const ValueKey('flow-inline-return-pill'),
      height: 28 * k,
      child: Stack(
        alignment: Alignment.center,
        children: [
          CustomPaint(
            size: Size(10 * k, 28 * k),
            painter: _VerticalArrowPainter(color: lineCol, strokeWidth: 1.15 * k, dashed: false),
          ),
          Semantics(
            container: true,
            label: text,
            excludeSemantics: true,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 1.5 * k),
              decoration: BoxDecoration(
                color: c.panelBg,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              ),
              child: Text(
                text,
                style: TapText.sans(10.4, height: 14.0, weight: FontWeight.w500, color: fg),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _VerticalArrowPainter extends CustomPainter {
  const _VerticalArrowPainter({required this.color, required this.strokeWidth, required this.dashed});

  final Color color;
  final double strokeWidth;
  final bool dashed;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    final cx = size.width / 2;
    final endY = size.height - 2;
    if (dashed) {
      var y = 1.0;
      while (y < endY - 3) {
        canvas.drawLine(Offset(cx, y), Offset(cx, math.min(y + 3, endY - 3)), paint);
        y += 6;
      }
    } else {
      canvas.drawLine(Offset(cx, 0), Offset(cx, endY - 1), paint);
    }

    final head = Path()
      ..moveTo(cx - 3.2, endY - 4.2)
      ..lineTo(cx, endY)
      ..lineTo(cx + 3.2, endY - 4.2);
    canvas.drawPath(head, paint);
  }

  @override
  bool shouldRepaint(_VerticalArrowPainter old) =>
      old.color != color || old.strokeWidth != strokeWidth || old.dashed != dashed;
}

class _ParallelForkHeader extends StatelessWidget {
  const _ParallelForkHeader({required this.label, this.colGap = 12.0, this.rightInset = 0.0, this.compact = false});

  final String label;
  final double colGap;
  final double rightInset;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lineCol = mix(c.fg, 0.16, c.border, space: MixSpace.srgb);

    return SizedBox(
      height: (compact ? 22.0 : 28.0) * k,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Positioned.fill(
            child: CustomPaint(
              painter: _ForkBracketPainter(
                color: lineCol,
                strokeWidth: 1.15 * k,
                colGap: colGap,
                rightInset: rightInset,
              ),
            ),
          ),
          Container(
            padding: EdgeInsets.symmetric(horizontal: (compact ? 7.5 : 9.0) * k, vertical: (compact ? 1.0 : 1.5) * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
            ),
            child: Text(
              label,
              style: TapText.sans(10.8, weight: FontWeight.w600, color: c.mutedFg),
            ),
          ),
        ],
      ),
    );
  }
}

class _ForkBracketPainter extends CustomPainter {
  const _ForkBracketPainter({
    required this.color,
    required this.strokeWidth,
    required this.colGap,
    required this.rightInset,
  });

  final Color color;
  final double strokeWidth;
  final double colGap;
  final double rightInset;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    final colW = math.max(0.0, (size.width - colGap) * 0.5);
    final leftX = colW * 0.5;
    final rightX = colW + colGap + math.max(0.0, colW - rightInset) * 0.5;
    final cx = size.width * 0.5;
    final barY = size.height * 0.5;
    final endY = size.height - 1.5;
    const r = 5.0;

    canvas.drawLine(Offset(cx, 0), Offset(cx, barY), paint);

    final path = Path()
      ..moveTo(leftX, endY - 1)
      ..lineTo(leftX, barY + r)
      ..quadraticBezierTo(leftX, barY, leftX + r, barY)
      ..lineTo(rightX - r, barY)
      ..quadraticBezierTo(rightX, barY, rightX, barY + r)
      ..lineTo(rightX, endY - 1);
    canvas.drawPath(path, paint);

    for (final x in [leftX, rightX]) {
      final head = Path()
        ..moveTo(x - 3.0, endY - 4.0)
        ..lineTo(x, endY)
        ..lineTo(x + 3.0, endY - 4.0);
      canvas.drawPath(head, paint);
    }
  }

  @override
  bool shouldRepaint(_ForkBracketPainter old) =>
      old.color != color || old.strokeWidth != strokeWidth || old.colGap != colGap || old.rightInset != rightInset;
}

class _ParallelMergeArrow extends StatelessWidget {
  const _ParallelMergeArrow({
    required this.colGap,
    this.rightInset = 0.0,
    required this.leftDashed,
    required this.rightDashed,
    this.compact = false,
  });

  final double colGap;
  final double rightInset;
  final bool leftDashed;
  final bool rightDashed;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lineCol = mix(c.fg, 0.18, c.border, space: MixSpace.srgb);
    return SizedBox(
      key: const ValueKey('flow-parallel-merge-arrow'),
      height: (compact ? 18.0 : 20.0) * k,
      child: CustomPaint(
        painter: _MergeBracketPainter(
          color: lineCol,
          strokeWidth: 1.15 * k,
          colGap: colGap,
          rightInset: rightInset,
          leftDashed: leftDashed,
          rightDashed: rightDashed,
        ),
      ),
    );
  }
}

class _MobileTwoBranchParallelRow extends MultiChildRenderObjectWidget {
  _MobileTwoBranchParallelRow({
    required Widget left,
    required Widget right,
    required this.colGap,
    required this.rightInset,
    required this.leftTailDashed,
    required this.rightTailDashed,
    required this.lineColor,
    required this.strokeWidth,
  }) : super(children: [left, right]);

  final double colGap;
  final double rightInset;
  final bool leftTailDashed;
  final bool rightTailDashed;
  final Color lineColor;
  final double strokeWidth;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderMobileTwoBranchParallelRow(colGap, rightInset, leftTailDashed, rightTailDashed, lineColor, strokeWidth);

  @override
  void updateRenderObject(BuildContext context, _RenderMobileTwoBranchParallelRow renderObject) {
    renderObject
      ..colGap = colGap
      ..rightInset = rightInset
      ..leftTailDashed = leftTailDashed
      ..rightTailDashed = rightTailDashed
      ..lineColor = lineColor
      ..strokeWidth = strokeWidth;
  }
}

class _MobileTwoBranchParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderMobileTwoBranchParallelRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _MobileTwoBranchParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _MobileTwoBranchParentData> {
  _RenderMobileTwoBranchParallelRow(
    this._colGap,
    this._rightInset,
    this._leftTailDashed,
    this._rightTailDashed,
    this._lineColor,
    this._strokeWidth,
  );

  double _colGap;
  set colGap(double v) {
    if (_colGap == v) return;
    _colGap = v;
    markNeedsLayout();
  }

  double _rightInset;
  set rightInset(double v) {
    if (_rightInset == v) return;
    _rightInset = v;
    markNeedsPaint();
  }

  bool _leftTailDashed;
  set leftTailDashed(bool v) {
    if (_leftTailDashed == v) return;
    _leftTailDashed = v;
    markNeedsPaint();
  }

  bool _rightTailDashed;
  set rightTailDashed(bool v) {
    if (_rightTailDashed == v) return;
    _rightTailDashed = v;
    markNeedsPaint();
  }

  Color _lineColor;
  set lineColor(Color v) {
    if (_lineColor == v) return;
    _lineColor = v;
    markNeedsPaint();
  }

  double _strokeWidth;
  set strokeWidth(double v) {
    if (_strokeWidth == v) return;
    _strokeWidth = v;
    markNeedsPaint();
  }

  double _leftH = 0;
  double _rightH = 0;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _MobileTwoBranchParentData) {
      child.parentData = _MobileTwoBranchParentData();
    }
  }

  @override
  void performLayout() {
    final left = firstChild;
    final right = left == null ? null : childAfter(left);
    if (left == null || right == null) {
      _leftH = 0;
      _rightH = 0;
      size = constraints.constrain(Size.zero);
      return;
    }
    final maxW = constraints.maxWidth.isFinite ? constraints.maxWidth : 370.0;
    final colW = math.max(0.0, (maxW - _colGap) * 0.5);
    final childConstraints = BoxConstraints(minWidth: colW, maxWidth: colW);
    left.layout(childConstraints, parentUsesSize: true);
    right.layout(childConstraints, parentUsesSize: true);

    (left.parentData! as _MobileTwoBranchParentData).offset = Offset.zero;
    (right.parentData! as _MobileTwoBranchParentData).offset = Offset(colW + _colGap, 0);

    _leftH = left.size.height;
    _rightH = right.size.height;
    final maxH = math.max(_leftH, _rightH);
    size = constraints.constrain(Size(maxW, maxH));
  }

  void _drawVerticalTail(Canvas canvas, double x, double y0, double y1, bool dashed, Paint paint) {
    if (y1 - y0 <= 0.5) return;
    if (!dashed) {
      canvas.drawLine(Offset(x, y0), Offset(x, y1), paint);
      return;
    }
    var y = y0;
    while (y < y1) {
      canvas.drawLine(Offset(x, y), Offset(x, math.min(y + 3.6, y1)), paint);
      y += 6.6;
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
    final maxH = size.height;
    if ((maxH - _leftH) <= 0.5 && (maxH - _rightH) <= 0.5) return;

    final colW = math.max(0.0, (size.width - _colGap) * 0.5);
    final leftX = offset.dx + colW * 0.5;
    final rightX = offset.dx + colW + _colGap + math.max(0.0, colW - _rightInset) * 0.5;
    final paint = Paint()
      ..color = _lineColor
      ..strokeWidth = _strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    _drawVerticalTail(context.canvas, leftX, offset.dy + _leftH, offset.dy + maxH, _leftTailDashed, paint);
    _drawVerticalTail(context.canvas, rightX, offset.dy + _rightH, offset.dy + maxH, _rightTailDashed, paint);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

class _MergeBracketPainter extends CustomPainter {
  const _MergeBracketPainter({
    required this.color,
    required this.strokeWidth,
    required this.colGap,
    required this.rightInset,
    required this.leftDashed,
    required this.rightDashed,
  });

  final Color color;
  final double strokeWidth;
  final double colGap;
  final double rightInset;
  final bool leftDashed;
  final bool rightDashed;

  void _drawMaybeDashed(Canvas canvas, Path path, Paint paint, bool dashed) {
    if (!dashed) {
      canvas.drawPath(path, paint);
      return;
    }
    for (final m in path.computeMetrics()) {
      var dist = 0.0;
      while (dist < m.length) {
        canvas.drawPath(m.extractPath(dist, math.min(dist + 3.6, m.length)), paint);
        dist += 6.6;
      }
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    final colW = math.max(0.0, (size.width - colGap) * 0.5);
    final leftX = colW * 0.5;
    final rightX = colW + colGap + math.max(0.0, colW - rightInset) * 0.5;
    final cx = size.width * 0.5;
    final barY = size.height * 0.45;
    final endY = size.height - 1.5;
    const r = 5.0;

    final leftPath = Path()
      ..moveTo(leftX, 0)
      ..lineTo(leftX, barY - r)
      ..quadraticBezierTo(leftX, barY, leftX + r, barY)
      ..lineTo(cx, barY);
    final rightPath = Path()
      ..moveTo(rightX, 0)
      ..lineTo(rightX, barY - r)
      ..quadraticBezierTo(rightX, barY, rightX - r, barY)
      ..lineTo(cx, barY);

    _drawMaybeDashed(canvas, leftPath, paint, leftDashed);
    _drawMaybeDashed(canvas, rightPath, paint, rightDashed);

    final stem = Path()
      ..moveTo(cx, barY)
      ..lineTo(cx, endY - 1);
    _drawMaybeDashed(canvas, stem, paint, leftDashed || rightDashed);

    final head = Path()
      ..moveTo(cx - 3.0, endY - 4.0)
      ..lineTo(cx, endY)
      ..lineTo(cx + 3.0, endY - 4.0);
    canvas.drawPath(head, paint);
  }

  @override
  bool shouldRepaint(_MergeBracketPainter old) =>
      old.color != color ||
      old.strokeWidth != strokeWidth ||
      old.colGap != colGap ||
      old.rightInset != rightInset ||
      old.leftDashed != leftDashed ||
      old.rightDashed != rightDashed;
}

class _ReturnLoopPainter extends CustomPainter {
  const _ReturnLoopPainter({required this.color, required this.strokeWidth});

  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.height < 14 || size.width < 6) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    final rightX = size.width - 2.0;
    const topY = 5.0;
    final botY = size.height - 5.0;
    const r = 4.5;

    // 底部向右圓角 + 右側向上 + 頂部向左圓角整條均以虛線繪製，頂部左端附指回箭頭
    final path = Path()
      ..moveTo(1.5, botY)
      ..lineTo(rightX - r, botY)
      ..quadraticBezierTo(rightX, botY, rightX, botY - r)
      ..lineTo(rightX, topY + r)
      ..quadraticBezierTo(rightX, topY, rightX - r, topY)
      ..lineTo(2.0, topY);
    for (final metric in path.computeMetrics()) {
      var dist = 0.0;
      while (dist < metric.length) {
        canvas.drawPath(metric.extractPath(dist, math.min(dist + 3.6, metric.length)), paint);
        dist += 6.6;
      }
    }
    final head = Path()
      ..moveTo(5.4, topY - 2.8)
      ..lineTo(1.5, topY)
      ..lineTo(5.4, topY + 2.8);
    canvas.drawPath(head, paint);
  }

  @override
  bool shouldRepaint(_ReturnLoopPainter old) => old.color != color || old.strokeWidth != strokeWidth;
}

class _DashedOutlineBox extends StatelessWidget {
  const _DashedOutlineBox({required this.child, this.compact = false});

  final Widget child;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return CustomPaint(
      painter: _DashedRectPainter(
        color: mix(c.fg, 0.14, c.border, space: MixSpace.srgb),
        strokeWidth: k,
        radius: TapSizes.radiusSm * k,
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: (compact ? 10 : 12) * k, vertical: (compact ? 6.5 : 9) * k),
        child: child,
      ),
    );
  }
}

class _DashedRectPainter extends CustomPainter {
  const _DashedRectPainter({required this.color, required this.strokeWidth, required this.radius});

  final Color color;
  final double strokeWidth;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke;
    final rrect = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    final path = Path()..addRRect(rrect);
    for (final metric in path.computeMetrics()) {
      var dist = 0.0;
      while (dist < metric.length) {
        final next = math.min(dist + 4.5, metric.length);
        canvas.drawPath(metric.extractPath(dist, next), paint);
        dist += 8.5;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedRectPainter old) =>
      old.color != color || old.strokeWidth != strokeWidth || old.radius != radius;
}
