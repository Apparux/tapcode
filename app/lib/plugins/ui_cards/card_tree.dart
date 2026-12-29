// 與輸入語法無關的輕量互動式卡片中間元件樹（Intermediate UI Card Tree）與互動狀態保留：
// 解析器（目前為 OpenUI Lang 1.0，未來可擴充其他格式）將內容求值並轉換為此元件樹，
// 繪製層（`ui_cards_view.dart`）僅依此樹渲染，不直接依賴特定語言的語法樹。
import 'dart:collection';

import 'package:flutter/widgets.dart';

/// 語義色調（僅走主題色 token，不接受外部色碼）。
enum UiCardTone { neutral, info, success, warning, danger }

/// 文字尺寸層級。
enum UiCardTextSize { xs, small, normal, large }

/// 間距檔位。
enum UiCardGap { none, xs, sm, md, lg, xl }

/// 對齊方式。
enum UiCardAlign { start, center, end, stretch }

/// 點擊動作（僅支援填入輸入框的純文字 `assistantText`，與更新卡片內部響應式狀態的 `onMutateCardState`）。
@immutable
class UiCardAction {
  const UiCardAction({this.assistantText, this.onMutateCardState});

  /// 經驗證合法（非空、<= 2000 字、不以 `/`、`!`、`#` 開頭）的填入輸入框文字。
  final String? assistantText;

  /// `@Set`、`@Reset` 等只修改本張卡片內部狀態的動作。
  final VoidCallback? onMutateCardState;

  /// 在目前是否可提供互動（若含 `assistantText`，必須存在會話輸入框才顯示按鈕）。
  bool canShow({required bool hasComposer, required bool interactive}) {
    if (!interactive) return false;
    if (assistantText != null) return hasComposer;
    return onMutateCardState != null;
  }
}

/// 中間元件樹節點基底。
sealed class UiCardNode {
  const UiCardNode({required this.id});

  /// 穩定節點識別碼（用於保留標籤頁、折疊項與按鈕選中狀態）。
  final String id;
}

enum UiCardSurfaceVariant { card, sunk, clear }

/// 容器卡片（`Card`）。
final class UiCardBoxNode extends UiCardNode {
  const UiCardBoxNode({
    required super.id,
    this.title,
    this.subtitle,
    this.variant = UiCardSurfaceVariant.card,
    this.direction = Axis.vertical,
    this.gap = UiCardGap.md,
    this.align = UiCardAlign.stretch,
    this.wrap = false,
    required this.children,
    this.pendingSlots = 0,
  });

  final String? title;
  final String? subtitle;
  final UiCardSurfaceVariant variant;
  final Axis direction;
  final UiCardGap gap;
  final UiCardAlign align;
  final bool wrap;
  final List<UiCardNode> children;
  final int pendingSlots;
}

/// 卡片標題列（`CardHeader`）。
final class UiCardHeaderNode extends UiCardNode {
  const UiCardHeaderNode({required super.id, this.title, this.subtitle});

  final String? title;
  final String? subtitle;
}

/// 橫向或縱向排列（`Stack`）。
final class UiCardStackNode extends UiCardNode {
  const UiCardStackNode({
    required super.id,
    this.direction = Axis.vertical,
    this.gap = UiCardGap.md,
    this.align = UiCardAlign.stretch,
    this.wrap = false,
    required this.children,
    this.pendingSlots = 0,
  });

  final Axis direction;
  final UiCardGap gap;
  final UiCardAlign align;
  final bool wrap;
  final List<UiCardNode> children;
  final int pendingSlots;
}

/// 分節區塊（`SectionBlock` + `SectionItem`）。
class UiCardSectionEntry {
  const UiCardSectionEntry({required this.value, required this.title, required this.children});

  final String value;
  final String title;
  final List<UiCardNode> children;
}

final class UiCardSectionBlockNode extends UiCardNode {
  const UiCardSectionBlockNode({required super.id, required this.sections, this.foldable = true});

  final List<UiCardSectionEntry> sections;
  final bool foldable;
}

/// 分隔線（`Separator`）。
final class UiCardSeparatorNode extends UiCardNode {
  const UiCardSeparatorNode({required super.id, this.vertical = false});

  final bool vertical;
}

/// 純文字段落／行內數值文字（`TextContent`、`Text`、`BoldText`）。
final class UiCardTextNode extends UiCardNode {
  const UiCardTextNode({
    required super.id,
    required this.text,
    this.subtext,
    this.size = UiCardTextSize.normal,
    this.bold = false,
    this.tabular = false,
    this.muted = false,
    this.subtextTone = UiCardTone.neutral,
  });

  final String text;
  final String? subtext;
  final UiCardTextSize size;
  final bool bold;
  final bool tabular;
  final bool muted;
  final UiCardTone subtextTone;
}

/// 輕量小節標題（`InlineHeader`）。
final class UiCardInlineHeaderNode extends UiCardNode {
  const UiCardInlineHeaderNode({required super.id, required this.heading, this.description});

  final String heading;
  final String? description;
}

/// 內嵌提示條（`Callout`、`TextCallout`，固定為左側 2.5px 細豎線樣式）。
final class UiCardCalloutNode extends UiCardNode {
  const UiCardCalloutNode({required super.id, this.tone = UiCardTone.info, this.title, this.description});

  final UiCardTone tone;
  final String? title;
  final String? description;
}

/// 單一或多個狀態小標籤（`Tag`、`TagBlock`）。
class UiCardTagEntry {
  const UiCardTagEntry({required this.text, this.tone = UiCardTone.neutral, this.large = false});

  final String text;
  final UiCardTone tone;
  final bool large;
}

final class UiCardTagsNode extends UiCardNode {
  const UiCardTagsNode({required super.id, required this.tags});

  final List<UiCardTagEntry> tags;
}

/// 卡片內純文字程式碼區塊（`CodeBlock`）。
final class UiCardCodeBlockNode extends UiCardNode {
  const UiCardCodeBlockNode({required super.id, required this.language, required this.code});

  final String language;
  final String code;
}

/// 編號清單（`ListBlock` + `ListItem`）。
class UiCardListEntry {
  const UiCardListEntry({required this.title, this.subtitle, this.actionLabel, this.action});

  final String title;
  final String? subtitle;
  final String? actionLabel;
  final UiCardAction? action;
}

final class UiCardListBlockNode extends UiCardNode {
  const UiCardListBlockNode({required super.id, required this.items, this.numbered = true, this.compact = false});

  final List<UiCardListEntry> items;
  final bool numbered;
  final bool compact;
}

/// 步驟清單（`Steps` + `StepsItem`）。
class UiCardStepEntry {
  const UiCardStepEntry({required this.title, required this.details});

  final String title;
  final String details;
}

final class UiCardStepsNode extends UiCardNode {
  const UiCardStepsNode({required super.id, required this.items});

  final List<UiCardStepEntry> items;
}

/// 表格（`Table` + `Col`，復用 `MarkdownPlainTable` 列寬規則）。
final class UiCardTableNode extends UiCardNode {
  const UiCardTableNode({
    required super.id,
    this.caption,
    required this.headers,
    required this.alignments,
    required this.rows,
  });

  final String? caption;
  final List<String> headers;
  final List<TextAlign?> alignments;
  final List<List<String>> rows;
}

/// 關鍵指標（`MetricIndicatorInline`、`MetricIndicatorWithStrikethrough`）。
final class UiCardMetricNode extends UiCardNode {
  const UiCardMetricNode({
    required super.id,
    required this.value,
    this.subtext,
    this.previousValue,
    this.trendText,
    this.trendTone = UiCardTone.neutral,
    this.inlineLayout = true,
  });

  final String value;
  final String? subtext;
  final String? previousValue;
  final String? trendText;
  final UiCardTone trendTone;
  final bool inlineLayout;
}

/// 圖表資料集系列。
class UiCardChartSeries {
  const UiCardChartSeries({required this.name, required this.values});

  final String name;
  final List<double?> values;
}

/// 縱向柱狀圖（`BarChart`：單系列或堆疊系列）。
final class UiCardColumnChartNode extends UiCardNode {
  const UiCardColumnChartNode({
    required super.id,
    required this.labels,
    required this.series,
    this.stacked = false,
    this.xLabel,
    this.yLabel,
  });

  final List<String> labels;
  final List<UiCardChartSeries> series;
  final bool stacked;
  final String? xLabel;
  final String? yLabel;
}

/// 橫向條形圖（`HorizontalBarChart`：單系列）。
final class UiCardHorizontalBarNode extends UiCardNode {
  const UiCardHorizontalBarNode({
    required super.id,
    required this.labels,
    required this.values,
    this.seriesName,
    this.xLabel,
    this.yLabel,
  });

  final List<String> labels;
  final List<double> values;
  final String? seriesName;
  final String? xLabel;
  final String? yLabel;
}

/// 單條多段佔比橫條（`SingleStackedBarChart`：1–3 段）。
final class UiCardStackedMeterNode extends UiCardNode {
  const UiCardStackedMeterNode({required super.id, required this.labels, required this.values});

  final List<String> labels;
  final List<double> values;
}

/// 折線圖（`LineChart`：1–3 條走 `TrendLineChart`，4 條以上走 `TrendSmallMultiples`）。
final class UiCardLineChartNode extends UiCardNode {
  const UiCardLineChartNode({required super.id, required this.labels, required this.series, this.xLabel, this.yLabel});

  final List<String> labels;
  final List<UiCardChartSeries> series;
  final String? xLabel;
  final String? yLabel;
}

/// 標籤頁（`Tabs` + `TabItem`）。
class UiCardTabEntry {
  const UiCardTabEntry({required this.value, required this.label, required this.children});

  final String value;
  final String label;
  final List<UiCardNode> children;
}

final class UiCardTabsNode extends UiCardNode {
  const UiCardTabsNode({required super.id, required this.tabs});

  final List<UiCardTabEntry> tabs;
}

/// 折疊清單（`Accordion` + `AccordionItem`）。
class UiCardAccordionEntry {
  const UiCardAccordionEntry({required this.value, required this.title, required this.children});

  final String value;
  final String title;
  final List<UiCardNode> children;
}

final class UiCardAccordionNode extends UiCardNode {
  const UiCardAccordionNode({required super.id, required this.items});

  final List<UiCardAccordionEntry> items;
}

/// 單顆或一組按鈕（`Button`、`Buttons`）。
class UiCardButtonItem {
  const UiCardButtonItem({required this.id, required this.label, required this.action, this.destructive = false});

  final String id;
  final String label;
  final UiCardAction action;
  final bool destructive;
}

final class UiCardButtonsNode extends UiCardNode {
  const UiCardButtonsNode({required super.id, required this.buttons, this.direction = Axis.horizontal});

  final List<UiCardButtonItem> buttons;
  final Axis direction;
}

/// 追問建議列（`FollowUpBlock` + `FollowUpItem`）。
final class UiCardFollowUpNode extends UiCardNode {
  const UiCardFollowUpNode({required super.id, required this.items});

  final List<UiCardButtonItem> items;
}

// ─────────────────────────────────────────────────────────────────────────────
// 渲染結果模型（成功文件／串流等待首個根節點／解析或上限錯誤）
// ─────────────────────────────────────────────────────────────────────────────

sealed class UiCardRenderResult {
  const UiCardRenderResult();
}

final class UiCardDocument extends UiCardRenderResult {
  const UiCardDocument({required this.root, this.skippedTypes = const [], this.incomplete = false});

  final UiCardNode root;

  /// 已略過的不支援或未知元件型別名稱（保持首次出現順序、去重）。
  final List<String> skippedTypes;

  /// 串流尚未結束、仍有未抵達或未閉合內容。
  final bool incomplete;
}

final class UiCardPending extends UiCardRenderResult {
  const UiCardPending();
}

final class UiCardFailure extends UiCardRenderResult {
  const UiCardFailure(this.reason);
  final String reason;
}

// ─────────────────────────────────────────────────────────────────────────────
// 抽取可見純文字（供對話內搜尋計數與讀屏摘要使用，不把屬性鍵名算入命中）
// ─────────────────────────────────────────────────────────────────────────────

String collectUiCardVisibleText(UiCardNode root) {
  final parts = <String>[];

  void walk(UiCardNode node) {
    switch (node) {
      case UiCardBoxNode(:final title, :final subtitle, :final children):
        if (title != null && title.isNotEmpty) parts.add(title);
        if (subtitle != null && subtitle.isNotEmpty) parts.add(subtitle);
        children.forEach(walk);
      case UiCardHeaderNode(:final title, :final subtitle):
        if (title != null && title.isNotEmpty) parts.add(title);
        if (subtitle != null && subtitle.isNotEmpty) parts.add(subtitle);
      case UiCardStackNode(:final children):
        children.forEach(walk);
      case UiCardSectionBlockNode(:final sections):
        for (final sec in sections) {
          if (sec.title.isNotEmpty) parts.add(sec.title);
          sec.children.forEach(walk);
        }
      case UiCardSeparatorNode():
        break;
      case UiCardTextNode(:final text, :final subtext):
        if (text.isNotEmpty) parts.add(text);
        if (subtext != null && subtext.isNotEmpty) parts.add(subtext);
      case UiCardInlineHeaderNode(:final heading, :final description):
        if (heading.isNotEmpty) parts.add(heading);
        if (description != null && description.isNotEmpty) parts.add(description);
      case UiCardCalloutNode(:final title, :final description):
        if (title != null && title.isNotEmpty) parts.add(title);
        if (description != null && description.isNotEmpty) parts.add(description);
      case UiCardTagsNode(:final tags):
        for (final tag in tags) {
          if (tag.text.isNotEmpty) parts.add(tag.text);
        }
      case UiCardCodeBlockNode(:final code):
        if (code.isNotEmpty) parts.add(code);
      case UiCardListBlockNode(:final items):
        for (final item in items) {
          if (item.title.isNotEmpty) parts.add(item.title);
          if (item.subtitle != null && item.subtitle!.isNotEmpty) parts.add(item.subtitle!);
          if (item.actionLabel != null && item.actionLabel!.isNotEmpty) parts.add(item.actionLabel!);
        }
      case UiCardStepsNode(:final items):
        for (final step in items) {
          if (step.title.isNotEmpty) parts.add(step.title);
          if (step.details.isNotEmpty) parts.add(step.details);
        }
      case UiCardTableNode(:final caption, :final headers, :final rows):
        if (caption != null && caption.isNotEmpty) parts.add(caption);
        parts.addAll(headers.where((h) => h.isNotEmpty));
        for (final r in rows) {
          parts.addAll(r.where((c) => c.isNotEmpty));
        }
      case UiCardMetricNode(:final value, :final subtext, :final previousValue, :final trendText):
        if (value.isNotEmpty) parts.add(value);
        if (subtext != null && subtext.isNotEmpty) parts.add(subtext);
        if (previousValue != null && previousValue.isNotEmpty) parts.add(previousValue);
        if (trendText != null && trendText.isNotEmpty) parts.add(trendText);
      case UiCardColumnChartNode(:final labels, :final series, :final xLabel, :final yLabel):
        if (xLabel != null && xLabel.isNotEmpty) parts.add(xLabel);
        if (yLabel != null && yLabel.isNotEmpty) parts.add(yLabel);
        parts.addAll(labels.where((l) => l.isNotEmpty));
        for (final s in series) {
          if (s.name.isNotEmpty) parts.add(s.name);
        }
      case UiCardHorizontalBarNode(:final labels, :final seriesName, :final xLabel, :final yLabel):
        if (seriesName != null && seriesName.isNotEmpty) parts.add(seriesName);
        if (xLabel != null && xLabel.isNotEmpty) parts.add(xLabel);
        if (yLabel != null && yLabel.isNotEmpty) parts.add(yLabel);
        parts.addAll(labels.where((l) => l.isNotEmpty));
      case UiCardStackedMeterNode(:final labels):
        parts.addAll(labels.where((l) => l.isNotEmpty));
      case UiCardLineChartNode(:final labels, :final series, :final xLabel, :final yLabel):
        if (xLabel != null && xLabel.isNotEmpty) parts.add(xLabel);
        if (yLabel != null && yLabel.isNotEmpty) parts.add(yLabel);
        parts.addAll(labels.where((l) => l.isNotEmpty));
        for (final s in series) {
          if (s.name.isNotEmpty) parts.add(s.name);
        }
      case UiCardTabsNode(:final tabs):
        for (final tab in tabs) {
          if (tab.label.isNotEmpty) parts.add(tab.label);
          tab.children.forEach(walk);
        }
      case UiCardAccordionNode(:final items):
        for (final item in items) {
          if (item.title.isNotEmpty) parts.add(item.title);
          item.children.forEach(walk);
        }
      case UiCardButtonsNode(:final buttons):
        for (final btn in buttons) {
          if (btn.label.isNotEmpty) parts.add(btn.label);
        }
      case UiCardFollowUpNode(:final items):
        for (final btn in items) {
          if (btn.label.isNotEmpty) parts.add(btn.label);
        }
    }
  }

  walk(root);
  return parts.join('\n');
}

// ─────────────────────────────────────────────────────────────────────────────
// 互動狀態保留快取（跨串流更新與虛擬清單滾出畫面再返回）
// ─────────────────────────────────────────────────────────────────────────────

class UiCardViewStateStore {
  final Map<String, String> activeTabs = {};
  final Map<String, Set<String>> openSections = {};
  final Map<String, int> selectedBuckets = {};
  bool showSource = false;
}

const int _maxViewStates = 256;
final LinkedHashMap<String, UiCardViewStateStore> _viewStateCache = LinkedHashMap();

UiCardViewStateStore uiCardViewStateFor(String cardSlotKey) {
  final existing = _viewStateCache.remove(cardSlotKey);
  if (existing != null) {
    _viewStateCache[cardSlotKey] = existing;
    return existing;
  }
  if (_viewStateCache.length >= _maxViewStates) {
    _viewStateCache.remove(_viewStateCache.keys.first);
  }
  final created = UiCardViewStateStore();
  _viewStateCache[cardSlotKey] = created;
  return created;
}

void clearUiCardViewStateCache() {
  _viewStateCache.clear();
}
