// 與格式無關的輕量嵌頁互動式卡片元件繪製層（僅依賴 `card_tree.dart` 中間元件樹，不依賴 OpenUI 解析器）：
// - 對齊正文左緣，只用一層 `1px c.border` 細框與主題中性面色（混色一律採 `MixSpace.srgb`，避免 OKLCH 無彩色相偏移）；
// - `Callout`／`TextCallout` 畫成左側 `2px` 細色線加一般文字色標題，預設無底，僅 `warning`／`danger` 帶極淡底；
// - `info` 採主題藍色而非品牌色，品牌色僅用於「已選取／已填入输入框」狀態；
// - 頂層橫向多張 `Card`（如三方案對比）直接並排各子卡單層細框，不套雙層大外框，手機窄屏自動轉為單列堆疊；
// - `Table` 直接復用 `MarkdownPlainTable` 列寬規則；圖表直接復用 `BucketColumnChart`、`RankedBarList`、`StackedBar`、`TrendLineChart`（單列讀數不重覆圖例）與 `TrendSmallMultiples`；
// - 所有文字只當純文字渲染，不解析 HTML、外部網址與圖片；
// - `Button`／`FollowUpBlock`／帶動作的 `ListItem` 僅支援填入當前會話輸入框（`↵` → `✓ 已填入输入框`）或切換卡片內部狀態，無會話處隱藏填入按鈕；
// - 未支援元件提示置於卡片底部單獨一行完整列出，對話流內標題右側提供 `</> 源码` 切換，流式輸出與虛擬清單滾出畫面再返回時保留標籤頁、折疊與選中桶位狀態。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../logic/chart_scale.dart' show niceCeiling;
import '../../logic/chat_find.dart' show findMatches;
import '../../state/ui_card_draft.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/charts/bar_list.dart';
import '../../ui/charts/chart_legend.dart';
import '../../ui/charts/chart_palette.dart';
import '../../ui/charts/column_chart.dart';
import '../../ui/charts/line_chart.dart';
import '../../ui/code_tones.dart' show codeTones;
import '../../ui/controls.dart' show mix;
import '../../ui/find.dart' show ChatFindScope, FindBlockScope;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/markdown.dart' show BlockFenceScope, FitMarkdownTables, MarkdownPlainTable;
import '../../ui/press_fill.dart';
import 'card_tree.dart';

/// 根據 `UiCardRenderResult` 繪製輕量嵌頁卡片（含串流等待、源碼檢視與失敗回退）。
class UiCardResultView extends StatefulWidget {
  const UiCardResultView({
    super.key,
    required this.source,
    required this.result,
    required this.baseSize,
    this.streaming = false,
    this.listenables = const [],
  });

  final String source;
  final UiCardRenderResult Function() result;
  final double baseSize;
  final bool streaming;
  final List<Listenable> listenables;

  @override
  State<UiCardResultView> createState() => _UiCardResultViewState();
}

class _UiCardResultViewState extends State<UiCardResultView> {
  void _onExternalChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    for (final l in widget.listenables) {
      l.addListener(_onExternalChanged);
    }
  }

  @override
  void didUpdateWidget(covariant UiCardResultView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.listenables != widget.listenables) {
      for (final l in oldWidget.listenables) {
        l.removeListener(_onExternalChanged);
      }
      for (final l in widget.listenables) {
        l.addListener(_onExternalChanged);
      }
    }
  }

  @override
  void dispose() {
    for (final l in widget.listenables) {
      l.removeListener(_onExternalChanged);
    }
    super.dispose();
  }

  String _resolveSlotKey(BuildContext context) {
    final blockKey = FindBlockScope.of(context);
    final fenceIdx = BlockFenceScope.indexOf(context);
    if (blockKey != null && blockKey.isNotEmpty) return '$blockKey#$fenceIdx';
    final prefix = widget.source.length <= 48 ? widget.source : widget.source.substring(0, 48);
    return 'adhoc#$fenceIdx#${prefix.hashCode}';
  }

  @override
  Widget build(BuildContext context) {
    final fitStatic = context.dependOnInheritedWidgetOfExactType<FitMarkdownTables>() != null;
    final tools = BlockFenceScope.toolsOf(context);
    final draftScope = UiCardDraftScope.maybeOf(context);
    final findQuery = ChatFindScope.of(context)?.query ?? '';
    final slotKey = _resolveSlotKey(context);
    final viewState = uiCardViewStateFor(slotKey);
    final outcome = widget.result();
    final canShowSourceToggle = !fitStatic && (tools || draftScope != null);

    return switch (outcome) {
      UiCardPending() => _PendingCard(baseSize: widget.baseSize),
      UiCardFailure(:final reason) => _FallbackSourceCard(
        source: widget.source,
        reason: reason,
        baseSize: widget.baseSize,
        findQuery: findQuery,
      ),
      UiCardDocument() => _UiCardScope(
        slotKey: slotKey,
        viewState: viewState,
        baseSize: widget.baseSize,
        findQuery: findQuery,
        interactive: !fitStatic,
        draftScope: draftScope,
        onRebuild: () {
          if (mounted) setState(() {});
        },
        child: viewState.showSource && canShowSourceToggle
            ? _SourceInspectionCard(
                source: widget.source,
                baseSize: widget.baseSize,
                findQuery: findQuery,
                onBack: () => setState(() => viewState.showSource = false),
              )
            : _DocumentBody(
                doc: outcome,
                streaming: widget.streaming,
                onShowSource: canShowSourceToggle ? () => setState(() => viewState.showSource = true) : null,
              ),
      ),
    };
  }
}

class _UiCardScope extends InheritedWidget {
  const _UiCardScope({
    required this.slotKey,
    required this.viewState,
    required this.baseSize,
    required this.findQuery,
    required this.interactive,
    required this.draftScope,
    required this.onRebuild,
    required super.child,
  });

  final String slotKey;
  final UiCardViewStateStore viewState;
  final double baseSize;
  final String findQuery;
  final bool interactive;
  final UiCardDraftScope? draftScope;
  final VoidCallback onRebuild;

  static _UiCardScope of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<_UiCardScope>()!;

  @override
  bool updateShouldNotify(_UiCardScope oldWidget) => true;
}

// ─────────────────────────────────────────────────────────────────────────────
// 頂層文件殼層（單層外框 vs 多卡並排不雙框、未支援略過提示、`</> 源码` 切換）
// ─────────────────────────────────────────────────────────────────────────────

class _DocumentBody extends StatelessWidget {
  const _DocumentBody({required this.doc, required this.streaming, this.onShowSource});

  final UiCardDocument doc;
  final bool streaming;
  final VoidCallback? onShowSource;

  String? _skippedSummary() {
    if (doc.skippedTypes.isEmpty) return null;
    return '已略过不支持的组件：${doc.skippedTypes.join('、')}';
  }

  bool _isMultiCardRow(UiCardNode node) =>
      node is UiCardStackNode &&
      node.direction == Axis.horizontal &&
      node.children.isNotEmpty &&
      node.children.every((c) => c is UiCardBoxNode);

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final skippedText = _skippedSummary();
    final endedIncompleteNote = (!streaming && doc.incomplete) ? '内容不完整，部分组件未输出' : null;
    final root = doc.root;

    // 頂層就是橫向多張 Card（例如三方案對比）：不包雙層大外框，只畫各子卡單層細邊。
    if (_isMultiCardRow(root)) {
      final hasTopBar = onShowSource != null || (streaming && doc.incomplete);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          if (hasTopBar)
            Row(
              children: [
                if (streaming && doc.incomplete)
                  Expanded(
                    child: Text(
                      '正在生成卡片…',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.5, height: 16, color: c.mutedFg),
                    ),
                  )
                else
                  const Spacer(),
                if (onShowSource != null) _SourceToggleButton(onTap: onShowSource!),
              ],
            ),
          _NodeDispatch(node: root, cardDepth: 0),
          if (endedIncompleteNote != null)
            Text(endedIncompleteNote, style: TapText.sans(11.5, height: 16, color: c.mutedFg)),
          if (skippedText != null) Text(skippedText, style: TapText.sans(11.5, height: 16, color: c.mutedFg)),
        ],
      );
    }

    // 頂層已是 Card：直接把底部提示與 `</> 源码` 合進第一層卡片。
    if (root is UiCardBoxNode) {
      return _CardBoxWidget(
        node: root,
        cardDepth: 1,
        skippedText: skippedText,
        endedIncompleteText: endedIncompleteNote,
        streamingIncomplete: streaming && doc.incomplete,
        onShowSource: onShowSource,
      );
    }

    // 頂層是垂直 Stack 或單一內容元件（如 `openuiLibrary` 的 `root = Stack([title, chart])`）：
    // 包一層輕量嵌頁細框，讓卡片與外圍對話正文邊界清晰。
    return _CardBoxWidget(
      node: UiCardBoxNode(
        id: root.id,
        children: root is UiCardStackNode && root.direction == Axis.vertical ? root.children : [root],
        gap: root is UiCardStackNode ? root.gap : UiCardGap.md,
        pendingSlots: root is UiCardStackNode ? root.pendingSlots : 0,
      ),
      cardDepth: 1,
      skippedText: skippedText,
      endedIncompleteText: endedIncompleteNote,
      streamingIncomplete: streaming && doc.incomplete,
      onShowSource: onShowSource,
    );
  }
}

class _SourceToggleButton extends StatelessWidget {
  const _SourceToggleButton({required this.onTap, this.showingSource = false});

  final VoidCallback onTap;
  final bool showingSource;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final label = showingSource ? '返回卡片' : '源码';
    return Semantics(
      button: true,
      label: showingSource ? '返回互动式卡片视图' : '查看互动式卡片源码',
      child: PressFill(
        onTap: onTap,
        radius: 6 * k,
        excludeFromSemantics: true,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 3 * k),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 3.5 * k,
            children: [
              TapIconView(showingSource ? TapIcon.chevronLeft : TapIcon.codeXml, size: 12 * k, color: c.mutedFg),
              Text(
                label,
                style: TapText.sans(11.5, height: 15, weight: FontWeight.w500, color: c.mutedFg),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SourceInspectionCard extends StatelessWidget {
  const _SourceInspectionCard({
    required this.source,
    required this.baseSize,
    required this.findQuery,
    required this.onBack,
  });

  final String source;
  final double baseSize;
  final String findQuery;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final tones = codeTones(c, dark: theme.dark);
    final k = cssPx(context);
    return Container(
      decoration: BoxDecoration(
        color: tones.codeBg,
        borderRadius: BorderRadius.circular(10 * k),
        border: Border.all(color: tones.codeBorder, width: 1),
      ),
      padding: EdgeInsets.fromLTRB(12 * k, 8 * k, 10 * k, 11 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            children: [
              Text(
                'openui',
                style: TapText.mono(11.5, height: 15, weight: FontWeight.w600, color: c.mutedFg),
              ),
              const Spacer(),
              _SourceToggleButton(onTap: onBack, showingSource: true),
            ],
          ),
          _HighlightedText(
            source.trimRight(),
            queryOverride: findQuery,
            style: TapText.mono(baseSize * 0.86, height: baseSize * 1.38, color: tones.codeFg),
          ),
        ],
      ),
    );
  }
}

class _PendingCard extends StatelessWidget {
  const _PendingCard({required this.baseSize});
  final double baseSize;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    return Semantics(
      label: '正在生成卡片…',
      child: Container(
        decoration: BoxDecoration(
          color: _cardSurfaceBg(c, dark: theme.dark),
          borderRadius: BorderRadius.circular(10 * k),
          border: Border.all(color: c.border, width: 1),
        ),
        padding: EdgeInsets.symmetric(horizontal: 13 * k, vertical: 11 * k),
        child: Text(
          '正在生成卡片…',
          style: TapText.sans(baseSize * 0.88, height: baseSize * 1.35, color: c.mutedFg),
        ),
      ),
    );
  }
}

class _FallbackSourceCard extends StatelessWidget {
  const _FallbackSourceCard({
    required this.source,
    required this.reason,
    required this.baseSize,
    required this.findQuery,
  });

  final String source;
  final String reason;
  final double baseSize;
  final String findQuery;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final tones = codeTones(c, dark: theme.dark);
    final k = cssPx(context);
    final display = source.length > 4000 ? '${source.substring(0, 4000)}\n…（后续内容已截断）' : source.trimRight();
    return Container(
      decoration: BoxDecoration(
        color: tones.codeBg,
        borderRadius: BorderRadius.circular(10 * k),
        border: Border.all(color: tones.codeBorder, width: 1),
      ),
      padding: EdgeInsets.fromLTRB(12 * k, 9 * k, 12 * k, 11 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Text(
            '卡片未能渲染：$reason',
            style: TapText.sans(11.5, height: 16, weight: FontWeight.w500, color: c.mutedFg),
          ),
          if (display.isNotEmpty)
            _HighlightedText(
              display,
              queryOverride: findQuery,
              style: TapText.mono(baseSize * 0.85, height: baseSize * 1.36, color: tones.codeFg),
            ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 節點分派
// ─────────────────────────────────────────────────────────────────────────────

class _NodeDispatch extends StatelessWidget {
  const _NodeDispatch({required this.node, required this.cardDepth, this.enclosingCardKey});

  final UiCardNode node;
  final int cardDepth;
  final String? enclosingCardKey;

  @override
  Widget build(BuildContext context) => switch (node) {
    UiCardBoxNode() => _CardBoxWidget(node: node as UiCardBoxNode, cardDepth: cardDepth + 1),
    UiCardHeaderNode() => _CardHeaderWidget(node: node as UiCardHeaderNode),
    UiCardStackNode() => _StackWidget(
      node: node as UiCardStackNode,
      cardDepth: cardDepth,
      enclosingCardKey: enclosingCardKey,
    ),
    UiCardSectionBlockNode() => _SectionBlockWidget(
      node: node as UiCardSectionBlockNode,
      cardDepth: cardDepth,
      enclosingCardKey: enclosingCardKey,
    ),
    UiCardSeparatorNode() => _SeparatorWidget(node: node as UiCardSeparatorNode),
    UiCardTextNode() => _TextNodeWidget(node: node as UiCardTextNode),
    UiCardInlineHeaderNode() => _InlineHeaderWidget(node: node as UiCardInlineHeaderNode),
    UiCardCalloutNode() => _CalloutWidget(node: node as UiCardCalloutNode),
    UiCardTagsNode() => _TagsWidget(node: node as UiCardTagsNode),
    UiCardCodeBlockNode() => _CodeBlockWidget(node: node as UiCardCodeBlockNode),
    UiCardListBlockNode() => _ListBlockWidget(node: node as UiCardListBlockNode, enclosingCardKey: enclosingCardKey),
    UiCardStepsNode() => _StepsWidget(node: node as UiCardStepsNode),
    UiCardTableNode() => _TableNodeWidget(node: node as UiCardTableNode),
    UiCardMetricNode() => _MetricWidget(node: node as UiCardMetricNode),
    UiCardColumnChartNode() => _ColumnChartWidget(node: node as UiCardColumnChartNode),
    UiCardHorizontalBarNode() => _HorizontalBarWidget(node: node as UiCardHorizontalBarNode),
    UiCardStackedMeterNode() => _StackedMeterWidget(node: node as UiCardStackedMeterNode),
    UiCardLineChartNode() => _LineChartWidget(node: node as UiCardLineChartNode),
    UiCardTabsNode() => _TabsWidget(
      node: node as UiCardTabsNode,
      cardDepth: cardDepth,
      enclosingCardKey: enclosingCardKey,
    ),
    UiCardAccordionNode() => _AccordionWidget(
      node: node as UiCardAccordionNode,
      cardDepth: cardDepth,
      enclosingCardKey: enclosingCardKey,
    ),
    UiCardButtonsNode() => _ButtonsWidget(node: node as UiCardButtonsNode, enclosingCardKey: enclosingCardKey),
    UiCardFollowUpNode() => _FollowUpWidget(node: node as UiCardFollowUpNode, enclosingCardKey: enclosingCardKey),
  };
}

double _gapPx(UiCardGap gap) => switch (gap) {
  UiCardGap.none => 0,
  UiCardGap.xs => 4,
  UiCardGap.sm => 6,
  UiCardGap.md => 10,
  UiCardGap.lg => 14,
  UiCardGap.xl => 18,
};

// ─────────────────────────────────────────────────────────────────────────────
// Card、CardHeader、Stack、SectionBlock、Separator
// ─────────────────────────────────────────────────────────────────────────────

class _CardBoxWidget extends StatelessWidget {
  const _CardBoxWidget({
    required this.node,
    required this.cardDepth,
    this.skippedText,
    this.endedIncompleteText,
    this.streamingIncomplete = false,
    this.onShowSource,
  });

  final UiCardBoxNode node;
  final int cardDepth;
  final String? skippedText;
  final String? endedIncompleteText;
  final bool streamingIncomplete;
  final VoidCallback? onShowSource;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final cardKey = '${scope.slotKey}#card#${node.id}';
    final picked = scope.draftScope?.controller?.isCardPicked(cardKey) ?? false;

    // 若首個子節點為 `CardHeader`，直接合併至卡片頂列，讓標題與右側 `</> 源码` 同行排齊。
    UiCardHeaderNode? mergedHeader;
    var bodyChildren = node.children;
    if (node.title == null &&
        node.direction == Axis.vertical &&
        bodyChildren.isNotEmpty &&
        bodyChildren.first is UiCardHeaderNode) {
      mergedHeader = bodyChildren.first as UiCardHeaderNode;
      bodyChildren = bodyChildren.sublist(1);
    }

    final title = node.title ?? mergedHeader?.title;
    final subtitle = node.subtitle ?? mergedHeader?.subtitle;
    final hasHeaderRow = title != null || subtitle != null || onShowSource != null || streamingIncomplete;

    final spacing = _gapPx(node.gap) * k;

    final headerWidget = hasHeaderRow
        ? Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 2 * k,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                spacing: 8 * k,
                children: [
                  if (title != null)
                    Expanded(
                      child: _HighlightedText(
                        title,
                        style: TapText.sans(
                          scope.baseSize * 0.96,
                          height: scope.baseSize * 1.35,
                          weight: FontWeight.w600,
                          color: c.fg,
                        ),
                      ),
                    )
                  else
                    const Spacer(),
                  if (streamingIncomplete) Text('生成中…', style: TapText.sans(11, height: 15, color: c.mutedFg)),
                  if (onShowSource != null) _SourceToggleButton(onTap: onShowSource!),
                ],
              ),
              if (subtitle != null)
                _HighlightedText(
                  subtitle,
                  style: TapText.sans(scope.baseSize * 0.84, height: scope.baseSize * 1.28, color: c.mutedFg),
                ),
            ],
          )
        : null;

    final footerNotes = <Widget>[
      if (endedIncompleteText != null)
        Text(endedIncompleteText!, style: TapText.sans(11.5, height: 16, color: c.mutedFg)),
      if (skippedText != null) Text(skippedText!, style: TapText.sans(11.5, height: 16, color: c.mutedFg)),
    ];

    final pinBottomAction =
        cardDepth <= 2 &&
        node.direction == Axis.vertical &&
        bodyChildren.isNotEmpty &&
        (hasHeaderRow || bodyChildren.length >= 2) &&
        (bodyChildren.last is UiCardButtonsNode || bodyChildren.last is UiCardFollowUpNode);

    Widget buildStandardBody() {
      final innerContent = node.direction == Axis.horizontal
          ? _StackWidget(
              node: UiCardStackNode(
                id: '${node.id}.row',
                direction: Axis.horizontal,
                gap: node.gap,
                align: node.align,
                wrap: node.wrap,
                children: bodyChildren,
                pendingSlots: node.pendingSlots,
              ),
              cardDepth: cardDepth,
              enclosingCardKey: cardKey,
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: spacing,
              children: [
                for (final child in bodyChildren)
                  _NodeDispatch(node: child, cardDepth: cardDepth, enclosingCardKey: cardKey),
                if (node.pendingSlots > 0) _StreamingSlotPlaceholder(k: k, colors: c, dark: dark),
              ],
            );

      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: spacing,
        children: [?headerWidget, innerContent, ...footerNotes],
      );
    }

    // 最多 2 層有框，或 `clear` 變體退化為無框小節，避免框套框。
    if (cardDepth > 2 || node.variant == UiCardSurfaceVariant.clear) {
      return Padding(
        padding: EdgeInsets.symmetric(vertical: 2 * k),
        child: buildStandardBody(),
      );
    }

    final baseBg = _cardSurfaceBg(c, dark: dark, sunk: node.variant == UiCardSurfaceVariant.sunk || cardDepth == 2);
    final borderColor = picked ? _srgbMix(c.brand, 0.48, c.border) : c.border;
    final bgColor = picked ? _srgbMix(c.brand, dark ? 0.09 : 0.045, baseBg) : baseBg;

    final Widget cardChild = pinBottomAction
        ? LayoutBuilder(
            builder: (context, cardBox) {
              if (!cardBox.hasBoundedHeight || !cardBox.maxHeight.isFinite) {
                return buildStandardBody();
              }
              // 等高並排時（_EqualHeightRow 第二階段緊高度約束）：上方內容靠頂，底部動作按鈕貼齊底緣，使同行各卡按鈕水平對齊。
              final topItems = bodyChildren.sublist(0, bodyChildren.length - 1);
              final bottomAction = bodyChildren.last;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: spacing,
                    children: [
                      ?headerWidget,
                      for (final child in topItems)
                        _NodeDispatch(node: child, cardDepth: cardDepth, enclosingCardKey: cardKey),
                      if (node.pendingSlots > 0) _StreamingSlotPlaceholder(k: k, colors: c, dark: dark),
                    ],
                  ),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 6 * k,
                    children: [
                      _NodeDispatch(node: bottomAction, cardDepth: cardDepth, enclosingCardKey: cardKey),
                      ...footerNotes,
                    ],
                  ),
                ],
              );
            },
          )
        : buildStandardBody();

    return Container(
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular((cardDepth == 1 ? 10 : 8) * k),
        border: Border.all(color: borderColor, width: 1),
      ),
      padding: EdgeInsets.symmetric(
        horizontal: (cardDepth == 1 ? 13 : 11) * k,
        vertical: (cardDepth == 1 ? 11 : 9) * k,
      ),
      child: cardChild,
    );
  }
}

class _CardHeaderWidget extends StatelessWidget {
  const _CardHeaderWidget({required this.node});
  final UiCardHeaderNode node;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 2 * k,
      children: [
        if (node.title != null)
          _HighlightedText(
            node.title!,
            style: TapText.sans(
              scope.baseSize * 0.96,
              height: scope.baseSize * 1.35,
              weight: FontWeight.w600,
              color: c.fg,
            ),
          ),
        if (node.subtitle != null)
          _HighlightedText(
            node.subtitle!,
            style: TapText.sans(scope.baseSize * 0.84, height: scope.baseSize * 1.28, color: c.mutedFg),
          ),
      ],
    );
  }
}

class _StackWidget extends StatelessWidget {
  const _StackWidget({required this.node, required this.cardDepth, this.enclosingCardKey});

  final UiCardStackNode node;
  final int cardDepth;
  final String? enclosingCardKey;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final gap = _gapPx(node.gap) * k;

    if (node.direction == Axis.vertical) {
      final cross = switch (node.align) {
        UiCardAlign.start => CrossAxisAlignment.start,
        UiCardAlign.center => CrossAxisAlignment.center,
        UiCardAlign.end => CrossAxisAlignment.end,
        UiCardAlign.stretch => CrossAxisAlignment.stretch,
      };
      return Column(
        crossAxisAlignment: cross,
        spacing: gap,
        children: [
          for (final child in node.children)
            _NodeDispatch(node: child, cardDepth: cardDepth, enclosingCardKey: enclosingCardKey),
          if (node.pendingSlots > 0) _StreamingSlotPlaceholder(k: k, colors: c, dark: dark),
        ],
      );
    }

    // 橫向 Stack：若全為子卡片或指標卡，在桌面按等寬等高分欄（最多 3–4 欄），在手機窄屏自動改為單列堆疊，絕不水平溢出。
    final allCardsOrMetrics =
        node.children.isNotEmpty && node.children.every((ch) => ch is UiCardBoxNode || ch is UiCardMetricNode);
    if (allCardsOrMetrics) {
      final allMetrics = node.children.every((ch) => ch is UiCardMetricNode);
      return LayoutBuilder(
        builder: (context, box) {
          final isMobile = box.maxWidth < (allMetrics ? 420 : 520) * k;
          if (isMobile) {
            if (allMetrics && node.children.length >= 2 && box.maxWidth >= 260 * k) {
              return _buildEqualGrid(context, cols: 2, gap: gap, c: c, k: k, dark: dark);
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: gap,
              children: [
                for (final child in node.children)
                  _NodeDispatch(node: child, cardDepth: cardDepth, enclosingCardKey: enclosingCardKey),
                if (node.pendingSlots > 0) _StreamingSlotPlaceholder(k: k, colors: c, dark: dark),
              ],
            );
          }
          final totalWithPending = node.children.length + (node.pendingSlots > 0 ? 1 : 0);
          final maxCols = (allMetrics && totalWithPending == 4 && box.maxWidth >= 560 * k) ? 4 : 3;
          final cols = math.min(maxCols, math.max(1, totalWithPending));
          return _buildEqualGrid(context, cols: cols, gap: gap, c: c, k: k, dark: dark);
        },
      );
    }

    final wrapCross = switch (node.align) {
      UiCardAlign.center => WrapCrossAlignment.center,
      UiCardAlign.end => WrapCrossAlignment.end,
      _ => WrapCrossAlignment.start,
    };
    return Wrap(
      spacing: gap,
      runSpacing: math.max(6 * k, gap * 0.75),
      crossAxisAlignment: wrapCross,
      children: [
        for (final child in node.children)
          _NodeDispatch(node: child, cardDepth: cardDepth, enclosingCardKey: enclosingCardKey),
      ],
    );
  }

  Widget _buildEqualGrid(
    BuildContext context, {
    required int cols,
    required double gap,
    required TapColors c,
    required double k,
    required bool dark,
  }) {
    final total = node.children.length + (node.pendingSlots > 0 ? 1 : 0);
    final rows = <Widget>[];
    for (var start = 0; start < total; start += cols) {
      final rowCells = <Widget>[];
      for (var col = 0; col < cols; col++) {
        final idx = start + col;
        if (idx < node.children.length) {
          rowCells.add(
            _NodeDispatch(node: node.children[idx], cardDepth: cardDepth, enclosingCardKey: enclosingCardKey),
          );
        } else if (idx == node.children.length && node.pendingSlots > 0) {
          rowCells.add(_StreamingSlotPlaceholder(k: k, colors: c, dark: dark));
        } else {
          rowCells.add(const SizedBox.shrink());
        }
      }
      rows.add(_EqualHeightRow(gap: gap, children: rowCells));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: gap, children: rows);
  }
}

class _SectionBlockWidget extends StatelessWidget {
  const _SectionBlockWidget({required this.node, required this.cardDepth, this.enclosingCardKey});

  final UiCardSectionBlockNode node;
  final int cardDepth;
  final String? enclosingCardKey;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    if (!node.foldable) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          for (final sec in node.sections)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                _HighlightedText(
                  sec.title,
                  style: TapText.sans(
                    scope.baseSize * 0.92,
                    height: scope.baseSize * 1.32,
                    weight: FontWeight.w600,
                    color: c.fg,
                  ),
                ),
                for (final ch in sec.children)
                  _NodeDispatch(node: ch, cardDepth: cardDepth, enclosingCardKey: enclosingCardKey),
              ],
            ),
        ],
      );
    }

    final openSet = scope.viewState.openSections.putIfAbsent(
      node.id,
      () => {for (final sec in node.sections) sec.value},
    );
    return _CollapsibleSectionList(
      entries: [for (final sec in node.sections) (value: sec.value, title: sec.title, children: sec.children)],
      openSet: openSet,
      cardDepth: cardDepth,
      enclosingCardKey: enclosingCardKey,
    );
  }
}

class _SeparatorWidget extends StatelessWidget {
  const _SeparatorWidget({required this.node});
  final UiCardSeparatorNode node;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    if (node.vertical) {
      return Container(width: 1, height: 14 * cssPx(context), color: c.border);
    }
    return Container(height: 1, color: c.border);
  }
}

class _StreamingSlotPlaceholder extends StatelessWidget {
  const _StreamingSlotPlaceholder({required this.k, required this.colors, required this.dark});
  final double k;
  final TapColors colors;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final bg = _srgbMix(colors.muted, dark ? 0.28 : 0.26, _cardSurfaceBg(colors, dark: dark));
    return Semantics(
      label: '等待后续内容…',
      child: CustomPaint(
        painter: _DashedBorderPainter(color: colors.borderStrong, fill: bg, radius: 8 * k),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text('等待后续内容…', style: TapText.sans(11.5, height: 16, color: colors.mutedFg)),
          ),
        ),
      ),
    );
  }
}

class _DashedBorderPainter extends CustomPainter {
  const _DashedBorderPainter({required this.color, required this.fill, required this.radius});
  final Color color;
  final Color fill;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rrect = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.drawRRect(rrect, Paint()..color = fill);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final path = Path()..addRRect(rrect);
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      const dash = 5.0;
      const gap = 4.0;
      while (distance < metric.length) {
        final next = math.min(distance + dash, metric.length);
        canvas.drawPath(metric.extractPath(distance, next), paint);
        distance += dash + gap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedBorderPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.fill != fill || oldDelegate.radius != radius;
}

// ─────────────────────────────────────────────────────────────────────────────
// 中性色混色（sRGB，避免 OKLCH 對無彩色插值偏粉／偏紫）與語意色（info 採藍色，不用品牌色）
// ─────────────────────────────────────────────────────────────────────────────

Color _srgbMix(Color a, double share, Color b) => mix(a, share, b, space: MixSpace.srgb);

Color _cardSurfaceBg(TapColors c, {required bool dark, bool sunk = false}) {
  final base = dark
      ? (c.surface != c.bg ? c.surface : _srgbMix(c.muted, 0.32, c.bg))
      : (c.panelBg != c.bg ? c.panelBg : c.surface);
  if (!sunk) return base;
  return _srgbMix(c.muted, dark ? 0.45 : 0.42, base);
}

Color _infoToneColor(TapColors c, {required bool dark}) {
  if (c.link != c.brand) return c.link;
  return dark ? const Color(0xFF6A9BCC) : const Color(0xFF2B6CB0);
}

Color _toneColor(TapColors c, UiCardTone tone, {required bool dark}) => switch (tone) {
  UiCardTone.neutral => c.mutedFg,
  UiCardTone.info => _infoToneColor(c, dark: dark),
  UiCardTone.success => c.success,
  UiCardTone.warning => c.warning,
  UiCardTone.danger => c.destructive,
};

class _TextNodeWidget extends StatelessWidget {
  const _TextNodeWidget({required this.node});
  final UiCardTextNode node;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);

    final (scale, lhScale) = switch (node.size) {
      UiCardTextSize.xs => (0.80, 1.24),
      UiCardTextSize.small => (0.87, 1.32),
      UiCardTextSize.normal => (0.93, 1.44),
      UiCardTextSize.large => (1.06, 1.38),
    };
    final baseStyle = TapText.sans(
      scope.baseSize * scale,
      height: scope.baseSize * lhScale,
      weight: node.bold ? FontWeight.w600 : FontWeight.w400,
      color: node.muted ? c.mutedFg : (node.bold || node.size == UiCardTextSize.large ? c.fg : c.fg2),
    );
    final style = node.tabular ? baseStyle.copyWith(fontFeatures: const [FontFeature.tabularFigures()]) : baseStyle;

    if (node.subtext == null || node.subtext!.isEmpty) {
      return _HighlightedText(node.text, style: style);
    }

    final subColor = node.subtextTone == UiCardTone.neutral ? c.mutedFg : _toneColor(c, node.subtextTone, dark: dark);
    return Wrap(
      spacing: 6 * k,
      runSpacing: 2 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _HighlightedText(node.text, style: style),
        _HighlightedText(
          node.subtext!,
          style: TapText.sans(
            scope.baseSize * 0.80,
            height: scope.baseSize * 1.24,
            weight: node.subtextTone == UiCardTone.neutral ? FontWeight.w400 : FontWeight.w600,
            color: subColor,
          ),
        ),
      ],
    );
  }
}

class _InlineHeaderWidget extends StatelessWidget {
  const _InlineHeaderWidget({required this.node});
  final UiCardInlineHeaderNode node;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 2 * k,
      children: [
        _HighlightedText(
          node.heading,
          style: TapText.sans(
            scope.baseSize * 0.94,
            height: scope.baseSize * 1.34,
            weight: FontWeight.w600,
            color: c.fg,
          ),
        ),
        if (node.description != null)
          _HighlightedText(
            node.description!,
            style: TapText.sans(scope.baseSize * 0.82, height: scope.baseSize * 1.26, color: c.mutedFg),
          ),
      ],
    );
  }
}

class _CalloutWidget extends StatelessWidget {
  const _CalloutWidget({required this.node});
  final UiCardCalloutNode node;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final baseBg = _cardSurfaceBg(c, dark: dark);

    final barColor = switch (node.tone) {
      UiCardTone.neutral => c.borderStrong,
      _ => _toneColor(c, node.tone, dark: dark),
    };
    final Color? bgColor = switch (node.tone) {
      UiCardTone.warning => _srgbMix(c.warning, dark ? 0.07 : 0.045, baseBg),
      UiCardTone.danger => _srgbMix(c.destructive, dark ? 0.07 : 0.045, baseBg),
      _ => null,
    };

    return Container(
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: bgColor != null
            ? BorderRadius.only(topRight: Radius.circular(5 * k), bottomRight: Radius.circular(5 * k))
            : null,
        border: Border(
          left: BorderSide(color: barColor, width: 2 * k),
        ),
      ),
      padding: bgColor != null
          ? EdgeInsets.fromLTRB(10 * k, 6 * k, 10 * k, 6 * k)
          : EdgeInsets.fromLTRB(9 * k, 1.5 * k, 4 * k, 1.5 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 2 * k,
        children: [
          if (node.title != null)
            _HighlightedText(
              node.title!,
              style: TapText.sans(
                scope.baseSize * 0.88,
                height: scope.baseSize * 1.30,
                weight: FontWeight.w600,
                color: c.fg,
              ),
            ),
          if (node.description != null)
            _HighlightedText(
              node.description!,
              style: TapText.sans(scope.baseSize * 0.86, height: scope.baseSize * 1.34, color: c.fg2),
            ),
        ],
      ),
    );
  }
}

class _TagsWidget extends StatelessWidget {
  const _TagsWidget({required this.node});
  final UiCardTagsNode node;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final baseBg = _cardSurfaceBg(c, dark: dark);
    final neutralTagBg = _srgbMix(c.muted, 0.65, baseBg);

    return Wrap(
      spacing: 6 * k,
      runSpacing: 5 * k,
      children: [
        for (final tag in node.tags)
          () {
            final (fg, bg, bd) = switch (tag.tone) {
              UiCardTone.neutral => (c.fg2, neutralTagBg, c.border),
              UiCardTone.info => (_infoToneColor(c, dark: dark), neutralTagBg, c.border),
              UiCardTone.success => (
                c.success,
                _srgbMix(c.success, dark ? 0.10 : 0.06, baseBg),
                _srgbMix(c.success, 0.22, c.border),
              ),
              UiCardTone.warning => (
                c.warning,
                _srgbMix(c.warning, dark ? 0.10 : 0.06, baseBg),
                _srgbMix(c.warning, 0.22, c.border),
              ),
              UiCardTone.danger => (
                c.destructive,
                _srgbMix(c.destructive, dark ? 0.10 : 0.06, baseBg),
                _srgbMix(c.destructive, 0.22, c.border),
              ),
            };
            return Container(
              padding: EdgeInsets.symmetric(horizontal: (tag.large ? 8.5 : 7) * k, vertical: (tag.large ? 3 : 2) * k),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(5 * k),
                border: Border.all(color: bd, width: 1),
              ),
              child: _HighlightedText(
                tag.text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(
                  tag.large ? 12 : 11,
                  height: tag.large ? 16 : 15,
                  weight: FontWeight.w600,
                  color: fg,
                ),
              ),
            );
          }(),
      ],
    );
  }
}

class _CodeBlockWidget extends StatelessWidget {
  const _CodeBlockWidget({required this.node});
  final UiCardCodeBlockNode node;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final tones = codeTones(c, dark: theme.dark);
    final k = cssPx(context);
    return Container(
      decoration: BoxDecoration(
        color: tones.codeBg,
        borderRadius: BorderRadius.circular(8 * k),
        border: Border.all(color: tones.codeBorder, width: 1),
      ),
      padding: EdgeInsets.fromLTRB(10 * k, 7 * k, 10 * k, 8 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          if (node.language.isNotEmpty)
            Text(
              node.language,
              style: TapText.mono(10.5, height: 14, weight: FontWeight.w500, color: c.mutedFg),
            ),
          _HighlightedText(
            node.code.trimRight(),
            style: TapText.mono(scope.baseSize * 0.84, height: scope.baseSize * 1.35, color: tones.codeFg),
          ),
        ],
      ),
    );
  }
}

class _ListBlockWidget extends StatelessWidget {
  const _ListBlockWidget({required this.node, this.enclosingCardKey});

  final UiCardListBlockNode node;
  final String? enclosingCardKey;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final hasComposer = scope.draftScope != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: (node.compact ? 5 : 7) * k,
      children: [
        for (final (idx, item) in node.items.indexed)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              SizedBox(
                width: 18 * k,
                child: Text(
                  node.numbered ? '${idx + 1}.' : '•',
                  style: TapText.sans(
                    scope.baseSize * 0.86,
                    height: scope.baseSize * 1.36,
                    weight: FontWeight.w600,
                    color: c.mutedFg,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 1.5 * k,
                  children: [
                    _HighlightedText(
                      item.title,
                      style: TapText.sans(
                        scope.baseSize * (node.compact ? 0.87 : 0.91),
                        height: scope.baseSize * 1.36,
                        weight: FontWeight.w500,
                        color: c.fg,
                      ),
                    ),
                    if (item.subtitle != null)
                      _HighlightedText(
                        item.subtitle!,
                        style: TapText.sans(scope.baseSize * 0.82, height: scope.baseSize * 1.28, color: c.mutedFg),
                      ),
                  ],
                ),
              ),
              if (item.action != null && item.action!.canShow(hasComposer: hasComposer, interactive: scope.interactive))
                _ActionPillButton(
                  buttonId: '${node.id}.item.$idx',
                  label: item.actionLabel ?? '选择',
                  action: item.action!,
                  enclosingCardKey: enclosingCardKey,
                  compact: true,
                ),
            ],
          ),
      ],
    );
  }
}

class _StepsWidget extends StatelessWidget {
  const _StepsWidget({required this.node});
  final UiCardStepsNode node;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final circleBg = _srgbMix(c.muted, 0.68, _cardSurfaceBg(c, dark: dark));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        for (final (idx, step) in node.items.indexed)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 9 * k,
            children: [
              Container(
                width: 20 * k,
                height: 20 * k,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: circleBg,
                  shape: BoxShape.circle,
                  border: Border.all(color: c.border, width: 1),
                ),
                child: Text(
                  '${idx + 1}',
                  style: TapText.sans(
                    11,
                    height: 14,
                    weight: FontWeight.w600,
                    color: c.fg2,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 2 * k,
                  children: [
                    _HighlightedText(
                      step.title,
                      style: TapText.sans(
                        scope.baseSize * 0.90,
                        height: scope.baseSize * 1.32,
                        weight: FontWeight.w600,
                        color: c.fg,
                      ),
                    ),
                    if (step.details.isNotEmpty)
                      _HighlightedText(
                        step.details,
                        style: TapText.sans(scope.baseSize * 0.84, height: scope.baseSize * 1.32, color: c.fg2),
                      ),
                  ],
                ),
              ),
            ],
          ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 資料與圖表（Table、MetricIndicator、BarChart、HorizontalBarChart、SingleStackedBarChart、LineChart）
// ─────────────────────────────────────────────────────────────────────────────

class _TableNodeWidget extends StatelessWidget {
  const _TableNodeWidget({required this.node});
  final UiCardTableNode node;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    final tableWidget = MarkdownPlainTable(
      headers: node.headers,
      alignments: [for (final a in node.alignments) a ?? TextAlign.left],
      rows: node.rows,
      fontSize: scope.baseSize,
      highlightQuery: scope.findQuery,
    );

    if (node.caption == null || node.caption!.isEmpty) return tableWidget;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 5 * k,
      children: [
        _HighlightedText(
          node.caption!,
          style: TapText.sans(
            scope.baseSize * 0.86,
            height: scope.baseSize * 1.30,
            weight: FontWeight.w600,
            color: c.fg2,
          ),
        ),
        tableWidget,
      ],
    );
  }
}

class _MetricWidget extends StatelessWidget {
  const _MetricWidget({required this.node});
  final UiCardMetricNode node;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final baseBg = _cardSurfaceBg(c, dark: dark);
    final isNeutralTrend = node.trendTone == UiCardTone.neutral;
    final trendColor = isNeutralTrend ? c.fg2 : _toneColor(c, node.trendTone, dark: dark);
    final trendBg = isNeutralTrend ? _srgbMix(c.muted, 0.65, baseBg) : _srgbMix(trendColor, dark ? 0.11 : 0.07, baseBg);

    final prevLabel = node.previousValue == null
        ? null
        : (node.previousValue!.startsWith('此前') ? node.previousValue! : '此前 ${node.previousValue!}');

    final secondLineParts = <String>[if (node.subtext != null && node.subtext!.isNotEmpty) node.subtext!, ?prevLabel];
    final secondLine = secondLineParts.isEmpty ? null : secondLineParts.join(' · ');

    final semParts = <String>[node.value, if (node.trendText != null) node.trendText!, ?secondLine];

    // 統一兩行結構：第一行「數值＋變化」，第二行「名稱 · 此前 …」，確保各指標格的名稱位置一致對齊。
    return Semantics(
      label: semParts.join('，'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 2 * k,
        children: [
          Wrap(
            spacing: 6 * k,
            runSpacing: 2 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _HighlightedText(
                node.value,
                style: TapText.sans(
                  scope.baseSize * 1.32,
                  height: scope.baseSize * 1.52,
                  weight: FontWeight.w700,
                  color: c.fg,
                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
              if (node.trendText != null)
                Container(
                  padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 1.5 * k),
                  decoration: BoxDecoration(color: trendBg, borderRadius: BorderRadius.circular(4 * k)),
                  child: _HighlightedText(
                    node.trendText!,
                    style: TapText.sans(
                      11,
                      height: 14.5,
                      weight: FontWeight.w600,
                      color: trendColor,
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                ),
            ],
          ),
          if (secondLine != null)
            _HighlightedText(
              secondLine,
              style: TapText.sans(
                scope.baseSize * 0.82,
                height: scope.baseSize * 1.26,
                color: c.mutedFg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
        ],
      ),
    );
  }
}

String _fmtChartNum(double v, String? unit) {
  final rounded = v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(1);
  return unit == null || unit.isEmpty ? rounded : '$rounded$unit';
}

List<int> _pickTickIndices(int count) {
  if (count <= 0) return const [];
  if (count <= 6) return [for (var i = 0; i < count; i++) i];
  final step = (count / 5).ceil();
  final ticks = <int>[for (var i = 0; i < count; i += step) i];
  if (ticks.last != count - 1) {
    if (count - 1 - ticks.last < (step ~/ 2)) {
      ticks[ticks.length - 1] = count - 1;
    } else {
      ticks.add(count - 1);
    }
  }
  return ticks;
}

class _ColumnChartWidget extends StatefulWidget {
  const _ColumnChartWidget({required this.node});
  final UiCardColumnChartNode node;

  @override
  State<_ColumnChartWidget> createState() => _ColumnChartWidgetState();
}

class _ColumnChartWidgetState extends State<_ColumnChartWidget> {
  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);
    final count = widget.node.labels.length;
    if (count == 0 || widget.node.series.isEmpty) return const SizedBox.shrink();

    double maxVal = 0;
    for (var b = 0; b < count; b++) {
      double colTotal = 0;
      for (final s in widget.node.series) {
        final v = b < s.values.length ? (s.values[b] ?? 0) : 0;
        if (v > 0) colTotal += v;
      }
      if (colTotal > maxVal) maxVal = colTotal;
    }
    final ceiling = niceCeiling(maxVal);
    final selected = (scope.viewState.selectedBuckets[widget.node.id] ?? (count - 1)).clamp(0, count - 1);

    final selDesc = widget.node.series.length == 1
        ? _fmtChartNum(widget.node.series.first.values[selected] ?? 0, null)
        : [
            for (final s in widget.node.series)
              '${s.name} ${_fmtChartNum(selected < s.values.length ? (s.values[selected] ?? 0) : 0, null)}',
          ].join(' · ');

    final semLabel = widget.node.yLabel ?? widget.node.xLabel ?? widget.node.series.first.name;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                semLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(
                  scope.baseSize * 0.86,
                  height: scope.baseSize * 1.28,
                  weight: FontWeight.w600,
                  color: c.fg2,
                ),
              ),
            ),
            Text(
              '${widget.node.labels[selected]}：$selDesc',
              style: TapText.sans(
                11.5,
                height: 16,
                weight: FontWeight.w500,
                color: c.mutedFg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ],
        ),
        if (widget.node.series.length > 1)
          ChartLegend(
            entries: [for (final (idx, s) in widget.node.series.indexed) legendEntry(palette.category(idx), s.name)],
          ),
        BucketColumnChart(
          count: count,
          segments: (index) => [
            for (final (sIdx, s) in widget.node.series.indexed)
              if (index < s.values.length && (s.values[index] ?? 0) > 0)
                (value: s.values[index]!, color: palette.category(sIdx)),
          ],
          ceiling: ceiling,
          ceilingLabel: _fmtChartNum(ceiling, null),
          selected: selected,
          onSelect: (idx) => setState(() => scope.viewState.selectedBuckets[widget.node.id] = idx),
          semanticsLabel: semLabel,
          describe: (idx) =>
              '${widget.node.labels[idx]}：${[for (final s in widget.node.series) '${s.name} ${_fmtChartNum(idx < s.values.length ? (s.values[idx] ?? 0) : 0, null)}'].join('，')}',
          ticks: _pickTickIndices(count),
          tickLabel: (idx) => widget.node.labels[idx],
        ),
      ],
    );
  }
}

class _HorizontalBarWidget extends StatelessWidget {
  const _HorizontalBarWidget({required this.node});
  final UiCardHorizontalBarNode node;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);
    final header = node.yLabel ?? node.seriesName;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        if (header != null && header.isNotEmpty)
          _HighlightedText(
            header,
            style: TapText.sans(
              scope.baseSize * 0.86,
              height: scope.baseSize * 1.28,
              weight: FontWeight.w600,
              color: c.fg2,
            ),
          ),
        RankedBarList(
          sort: false,
          color: palette.category(0),
          items: [
            for (var i = 0; i < node.labels.length; i++)
              (
                name: node.labels[i],
                value: math.max(0, i < node.values.length ? node.values[i] : 0),
                text: _fmtChartNum(i < node.values.length ? node.values[i] : 0, null),
                mark: null,
              ),
          ],
        ),
      ],
    );
  }
}

class _StackedMeterWidget extends StatelessWidget {
  const _StackedMeterWidget({required this.node});
  final UiCardStackedMeterNode node;

  Color _segmentColor(TapColors c, ChartPalette palette, String label, int idx) {
    final lower = label.toLowerCase();
    if (lower.contains('通过') || lower.contains('成功') || lower.contains('pass') || lower.contains('ok')) {
      return c.success;
    }
    if (lower.contains('失败') || lower.contains('错误') || lower.contains('fail') || lower.contains('err')) {
      return c.destructive;
    }
    if (lower.contains('跳过') || lower.contains('等待') || lower.contains('warn')) {
      return c.warning;
    }
    return palette.category(idx);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);
    final total = node.values.fold<double>(0, (a, b) => a + math.max(0, b));

    final parts = <StackedPart>[
      for (var i = 0; i < node.labels.length; i++)
        (
          value: math.max(0, node.values[i]),
          color: _segmentColor(c, palette, node.labels[i], i),
          label: node.labels[i],
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        StackedBar(parts: parts, total: math.max(1, total), height: 8),
        ChartLegend(
          entries: [for (final p in parts) legendEntry(p.color, '${p.label} ${_fmtChartNum(p.value, null)}')],
        ),
      ],
    );
  }
}

class _LineChartWidget extends StatelessWidget {
  const _LineChartWidget({required this.node});
  final UiCardLineChartNode node;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);

    final trendSeries = <TrendSeries>[
      for (final (idx, s) in node.series.indexed)
        (
          name: s.name,
          color: palette.category(idx),
          values: [for (var i = 0; i < node.labels.length; i++) i < s.values.length ? s.values[i] : null],
        ),
    ];

    double peak = 0;
    for (final s in trendSeries) {
      for (final v in s.values) {
        if (v != null && v > peak) peak = v;
      }
    }
    final ceiling = niceCeiling(peak);
    final ceilingStr = _fmtChartNum(ceiling, null);
    final axisW = math.max(36.0, ceilingStr.length * 8.0 + 10.0);
    final semLabel = node.yLabel ?? node.xLabel ?? trendSeries.first.name;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        if (node.yLabel != null && node.yLabel!.isNotEmpty)
          _HighlightedText(
            node.yLabel!,
            style: TapText.sans(
              scope.baseSize * 0.86,
              height: scope.baseSize * 1.28,
              weight: FontWeight.w600,
              color: c.fg2,
            ),
          ),
        if (trendSeries.length <= 3)
          TrendLineChart(
            series: trendSeries,
            labels: node.labels,
            format: (v) => _fmtChartNum(v, null),
            maxValue: ceiling,
            height: 120,
            axisWidth: axisW,
            legend: false,
            showMeanLine: false,
            semanticsLabel: semLabel,
          )
        else
          TrendSmallMultiples(
            series: trendSeries,
            labels: node.labels,
            format: (v) => _fmtChartNum(v, null),
            maxValue: ceiling,
          ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Tabs、Accordion 與 SectionBlock 共用可折疊列表
// ─────────────────────────────────────────────────────────────────────────────

class _TabsWidget extends StatelessWidget {
  const _TabsWidget({required this.node, required this.cardDepth, this.enclosingCardKey});

  final UiCardTabsNode node;
  final int cardDepth;
  final String? enclosingCardKey;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    if (node.tabs.isEmpty) return const SizedBox.shrink();

    final baseBg = _cardSurfaceBg(c, dark: dark);
    final trackBg = dark ? _srgbMix(c.bg, 0.50, baseBg) : _srgbMix(c.muted, 0.68, baseBg);
    final stored = scope.viewState.activeTabs[node.id];
    final activeEntry = node.tabs.firstWhere((t) => t.value == stored, orElse: () => node.tabs.first);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Container(
            padding: EdgeInsets.all(2.5 * k),
            decoration: BoxDecoration(
              color: trackBg,
              borderRadius: BorderRadius.circular(7 * k),
              border: Border.all(color: c.border, width: 1),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 2 * k,
              children: [
                for (final tab in node.tabs)
                  _TabSegmentButton(
                    label: tab.label,
                    selected: tab.value == activeEntry.value,
                    interactive: scope.interactive,
                    onTap: () {
                      scope.viewState.activeTabs[node.id] = tab.value;
                      scope.onRebuild();
                    },
                  ),
              ],
            ),
          ),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            for (final child in activeEntry.children)
              _NodeDispatch(node: child, cardDepth: cardDepth, enclosingCardKey: enclosingCardKey),
          ],
        ),
      ],
    );
  }
}

class _TabSegmentButton extends StatefulWidget {
  const _TabSegmentButton({
    required this.label,
    required this.selected,
    required this.interactive,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool interactive;
  final VoidCallback onTap;

  @override
  State<_TabSegmentButton> createState() => _TabSegmentButtonState();
}

class _TabSegmentButtonState extends State<_TabSegmentButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final baseBg = _cardSurfaceBg(c, dark: dark);
    final selectedBg = dark ? _srgbMix(c.muted, 0.72, baseBg) : baseBg;
    final hoverBg = _srgbMix(c.muted, 0.45, baseBg);
    return Semantics(
      button: true,
      selected: widget.selected,
      label: widget.label,
      child: MouseRegion(
        cursor: widget.interactive ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: PressFill(
          onTap: widget.interactive ? widget.onTap : null,
          radius: 5 * k,
          excludeFromSemantics: true,
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 4.5 * k),
            decoration: BoxDecoration(
              color: widget.selected
                  ? selectedBg
                  : _hovered && widget.interactive
                  ? hoverBg
                  : const Color(0x00000000),
              borderRadius: BorderRadius.circular(5 * k),
            ),
            child: _HighlightedText(
              widget.label,
              maxLines: 1,
              style: TapText.sans(
                12,
                height: 16,
                weight: widget.selected ? FontWeight.w600 : FontWeight.w500,
                color: widget.selected ? c.fg : c.mutedFg,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AccordionWidget extends StatelessWidget {
  const _AccordionWidget({required this.node, required this.cardDepth, this.enclosingCardKey});

  final UiCardAccordionNode node;
  final int cardDepth;
  final String? enclosingCardKey;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final openSet = scope.viewState.openSections.putIfAbsent(node.id, () => <String>{});
    return _CollapsibleSectionList(
      entries: [for (final it in node.items) (value: it.value, title: it.title, children: it.children)],
      openSet: openSet,
      cardDepth: cardDepth,
      enclosingCardKey: enclosingCardKey,
    );
  }
}

class _CollapsibleSectionList extends StatelessWidget {
  const _CollapsibleSectionList({
    required this.entries,
    required this.openSet,
    required this.cardDepth,
    this.enclosingCardKey,
  });

  final List<({String value, String title, List<UiCardNode> children})> entries;
  final Set<String> openSet;
  final int cardDepth;
  final String? enclosingCardKey;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    if (entries.isEmpty) return const SizedBox.shrink();

    final query = scope.findQuery;

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8 * k),
        border: Border.all(color: c.border, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (idx, item) in entries.indexed) ...[
            if (idx > 0) Container(height: 1, color: c.border),
            () {
              var forceOpenForSearch = false;
              if (query.isNotEmpty) {
                final hay = item.children.map(collectUiCardVisibleText).join('\n');
                if (findMatches(hay, query).isNotEmpty) {
                  forceOpenForSearch = true;
                }
              }
              final isOpen = !scope.interactive || forceOpenForSearch || openSet.contains(item.value);
              void toggle() {
                if (!scope.interactive) return;
                if (openSet.contains(item.value)) {
                  openSet.remove(item.value);
                } else {
                  openSet.add(item.value);
                }
                scope.onRebuild();
              }

              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Semantics(
                    button: true,
                    expanded: isOpen,
                    label: item.title,
                    child: PressFill(
                      onTap: scope.interactive ? toggle : null,
                      radius: 7 * k,
                      excludeFromSemantics: true,
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: 8.5 * k),
                        child: Row(
                          spacing: 8 * k,
                          children: [
                            TapIconView(
                              isOpen ? TapIcon.chevronDown : TapIcon.chevronRight,
                              size: 13.5 * k,
                              color: c.mutedFg,
                            ),
                            Expanded(
                              child: _HighlightedText(
                                item.title,
                                style: TapText.sans(
                                  scope.baseSize * 0.89,
                                  height: scope.baseSize * 1.32,
                                  weight: FontWeight.w600,
                                  color: c.fg,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (isOpen && item.children.isNotEmpty)
                    Padding(
                      padding: EdgeInsets.fromLTRB(12 * k, 0, 12 * k, 10 * k),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 8 * k,
                        children: [
                          for (final child in item.children)
                            _NodeDispatch(node: child, cardDepth: cardDepth, enclosingCardKey: enclosingCardKey),
                        ],
                      ),
                    ),
                ],
              );
            }(),
          ],
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Button、Buttons、FollowUpBlock（次級細框 + `↵` 圖示 → `✓ 已填入输入框`）
// ─────────────────────────────────────────────────────────────────────────────

class _ButtonsWidget extends StatelessWidget {
  const _ButtonsWidget({required this.node, this.enclosingCardKey});

  final UiCardButtonsNode node;
  final String? enclosingCardKey;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final k = cssPx(context);
    final hasComposer = scope.draftScope != null;
    final visible = [
      for (final b in node.buttons)
        if (b.action.canShow(hasComposer: hasComposer, interactive: scope.interactive)) b,
    ];
    if (visible.isEmpty) return const SizedBox.shrink();

    if (node.direction == Axis.vertical) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          for (final b in visible)
            _ActionPillButton(buttonId: b.id, label: b.label, action: b.action, enclosingCardKey: enclosingCardKey),
        ],
      );
    }

    return Wrap(
      spacing: 8 * k,
      runSpacing: 6 * k,
      children: [
        for (final b in visible)
          _ActionPillButton(buttonId: b.id, label: b.label, action: b.action, enclosingCardKey: enclosingCardKey),
      ],
    );
  }
}

class _FollowUpWidget extends StatelessWidget {
  const _FollowUpWidget({required this.node, this.enclosingCardKey});

  final UiCardFollowUpNode node;
  final String? enclosingCardKey;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final k = cssPx(context);
    final hasComposer = scope.draftScope != null;
    final visible = [
      for (final item in node.items)
        if (item.action.canShow(hasComposer: hasComposer, interactive: scope.interactive)) item,
    ];
    if (visible.isEmpty) return const SizedBox.shrink();

    return Wrap(
      spacing: 7 * k,
      runSpacing: 6 * k,
      children: [
        for (final item in visible)
          _ActionPillButton(
            buttonId: item.id,
            label: item.label,
            action: item.action,
            enclosingCardKey: enclosingCardKey,
          ),
      ],
    );
  }
}

class _ActionPillButton extends StatefulWidget {
  const _ActionPillButton({
    required this.buttonId,
    required this.label,
    required this.action,
    this.enclosingCardKey,
    this.compact = false,
  });

  final String buttonId;
  final String label;
  final UiCardAction action;
  final String? enclosingCardKey;
  final bool compact;

  @override
  State<_ActionPillButton> createState() => _ActionPillButtonState();
}

class _ActionPillButtonState extends State<_ActionPillButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final scope = _UiCardScope.of(context);
    final draftScope = scope.draftScope;
    final controller = draftScope?.controller;
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final baseBg = _cardSurfaceBg(c, dark: dark);

    final hasAssistantInsert = widget.action.assistantText != null;
    final enabled = scope.interactive && (!hasAssistantInsert || (draftScope != null && draftScope.canInput));
    final buttonKey = '${scope.slotKey}#btn#${widget.buttonId}';
    final picked = hasAssistantInsert && (controller?.isButtonPicked(buttonKey) ?? false);

    void handleTap() {
      if (!enabled) return;
      widget.action.onMutateCardState?.call();
      if (hasAssistantInsert && controller != null) {
        controller.insert(text: widget.action.assistantText!, buttonKey: buttonKey, cardKey: widget.enclosingCardKey);
      }
    }

    final fg = !enabled
        ? c.mutedFg.withValues(alpha: 0.55)
        : picked
        ? c.brand
        : c.fg;
    final borderColor = !enabled
        ? c.border.withValues(alpha: 0.65)
        : picked
        ? _srgbMix(c.brand, 0.48, c.border)
        : _hovered
        ? c.ring.withValues(alpha: 0.55)
        : c.border;
    final bgColor = picked
        ? _srgbMix(c.brand, dark ? 0.11 : 0.07, baseBg)
        : _hovered && enabled
        ? _srgbMix(c.muted, 0.60, baseBg)
        : (dark ? _srgbMix(c.muted, 0.30, baseBg) : baseBg);

    final displayLabel = picked ? '已填入输入框' : widget.label;

    return Semantics(
      button: true,
      enabled: enabled,
      selected: picked,
      label: hasAssistantInsert ? (picked ? '${widget.label}，已填入输入框' : '${widget.label}，填入输入框') : widget.label,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: PressFill(
          onTap: enabled ? handleTap : null,
          radius: 7 * k,
          excludeFromSemantics: true,
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: (widget.compact ? 8 : 10) * k,
              vertical: (widget.compact ? 4 : 5.5) * k,
            ),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(7 * k),
              border: Border.all(color: borderColor, width: 1),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 5 * k,
              children: [
                if (hasAssistantInsert)
                  TapIconView(
                    picked ? TapIcon.check : TapIcon.cornerDownLeft,
                    size: 12 * k,
                    color: picked ? c.brand : c.mutedFg,
                    stroke: picked ? 2.2 : 1.85,
                  ),
                Flexible(
                  child: _HighlightedText(
                    displayLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(widget.compact ? 11.5 : 12, height: 16, weight: FontWeight.w500, color: fg),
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

// ─────────────────────────────────────────────────────────────────────────────
// 對話內搜尋高亮純文字元件
// ─────────────────────────────────────────────────────────────────────────────

class _HighlightedText extends StatelessWidget {
  const _HighlightedText(this.text, {required this.style, this.maxLines, this.overflow, this.queryOverride});

  final String text;
  final TextStyle style;
  final int? maxLines;
  final TextOverflow? overflow;
  final String? queryOverride;

  @override
  Widget build(BuildContext context) {
    final query = queryOverride ?? ChatFindScope.of(context)?.query ?? '';
    if (query.isEmpty || text.isEmpty) {
      return Text(text, style: style, maxLines: maxLines, overflow: overflow);
    }
    final matches = findMatches(text, query);
    if (matches.isEmpty) {
      return Text(text, style: style, maxLines: maxLines, overflow: overflow);
    }

    final c = TapTheme.colorsOf(context);
    final hitStyle = style.copyWith(backgroundColor: c.warning.withValues(alpha: 0.36));
    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final (start, end) in matches) {
      if (start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, start), style: style));
      }
      spans.add(TextSpan(text: text.substring(start, end), style: hitStyle));
      cursor = end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor), style: style));
    }
    return Text.rich(
      TextSpan(style: style, children: spans),
      maxLines: maxLines,
      overflow: overflow ?? TextOverflow.clip,
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 同行等高橫排佈局（兩階段寬鬆測高 → 緊約束等高，不呼叫 getMaxIntrinsicHeight 以相容 LayoutBuilder）
// ─────────────────────────────────────────────────────────────────────────────

class _EqualHeightRow extends MultiChildRenderObjectWidget {
  const _EqualHeightRow({required this.gap, required super.children});

  final double gap;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderEqualHeightRow(gap);

  @override
  void updateRenderObject(BuildContext context, _RenderEqualHeightRow renderObject) {
    renderObject.gap = gap;
  }
}

class _EqualHeightParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderEqualHeightRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _EqualHeightParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _EqualHeightParentData> {
  _RenderEqualHeightRow(this._gap);

  double _gap;
  double get gap => _gap;
  set gap(double value) {
    if (_gap == value) return;
    _gap = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _EqualHeightParentData) {
      child.parentData = _EqualHeightParentData();
    }
  }

  @override
  void performLayout() {
    final count = childCount;
    if (count == 0) {
      size = constraints.smallest;
      return;
    }
    final maxWidth = constraints.hasBoundedWidth ? constraints.maxWidth : 600.0;
    final totalGap = _gap * (count - 1);
    final cellWidth = math.max(0.0, (maxWidth - totalGap) / count);

    var maxHeight = 0.0;
    RenderBox? child = firstChild;
    while (child != null) {
      child.layout(BoxConstraints(minWidth: cellWidth, maxWidth: cellWidth), parentUsesSize: true);
      if (child.size.height > maxHeight) maxHeight = child.size.height;
      child = (child.parentData! as _EqualHeightParentData).nextSibling;
    }

    var x = 0.0;
    child = firstChild;
    while (child != null) {
      if (count > 1 || (child.size.height - maxHeight).abs() > 0.5) {
        child.layout(BoxConstraints.tightFor(width: cellWidth, height: maxHeight), parentUsesSize: true);
      }
      final pd = child.parentData! as _EqualHeightParentData;
      pd.offset = Offset(x, 0);
      x += cellWidth + _gap;
      child = pd.nextSibling;
    }

    size = constraints.constrain(Size(maxWidth, maxHeight));
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return defaultHitTestChildren(result, position: position);
  }
}
