// diff 的畫面。對應 web/src/DiffView.tsx（Diff、SplitToggle）、HunkBar.tsx 與 styles.css 的 .diff、.diff-line、.diff-num、
// .diff-text、.diff-split、.diff-side、.diff-more、.diff-hunk-bar：
// - 上下排列（unified）：每一行左邊 3.4em 的行號欄（刪除的行用舊檔的行號），新增淡綠、刪除淡紅；字是 12×縮放的等寬字、
//   行高 1.5（照網頁端的小數行高佔高，見 ui/css_lines.dart），太長的照字換行。區塊之間一條虛線。
// - 左右對照（電腦上夠寬時）：左邊改動前、右邊改動後，只有一邊有東西時另一邊是斜線底的空格。
// - 每一段上方一列（「改动」的未提交、修改過的檔案）：「第 N 行起」與「撤销这段」，按了先問一次（淡的警告底），撤銷鍵出現
//   後 0.6 秒才按得下；錯誤寫在這一列上。
// 行號可以點（給了 onLine 時：右側「改动」在那一行寫評論）；below 是畫在某一行下面的東西（評論、正在寫的評論），那一行
// 的行號換成品牌色、加粗。對話裡展開的編輯步驟也用它（Conversation.tsx 的 StepDetail）：每一行的字經 text 換成對話內搜尋
// 標示的樣子；行號不能選字（`.diff-num` 的 user-select: none），選字、引用只拿到程式碼。
import 'dart:math' as math;

import 'package:flutter/rendering.dart'
    show
        BoxHitTestResult,
        ContainerBoxParentData,
        ContainerRenderObjectMixin,
        RenderBox,
        RenderBoxContainerDefaultsMixin,
        Selectable,
        SelectedContent;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../logic/diff.dart';
import '../../logic/transcript.dart' show Hunk;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TapButton, TapTextButton, TouchHitPad, mix;
import '../../ui/css_lines.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/option_menu.dart' show DangerButton;
import '../../ui/toast.dart' show showToast;
import '../../ui/ui_scale.dart';
import 'inspector_parts.dart' show InspIconButton;

/// 左右對照至少要這麼寬（CSS 像素；每一邊才放得下大約四十個字），不夠寬時照舊上下排列。
const splitMinWidth = 600.0;

/// 電腦上看 diff 時的「左右对照」開關（記在這台裝置上）。[narrow]：右側欄不夠寬，選了也先上下排列；
/// 傳入 [onExpand] 時，窄欄點擊且視窗足夠寬時改以寬浮層展開左右對照，否則明確提示寬度限制。
class SplitToggle extends StatelessWidget {
  const SplitToggle({super.key, required this.split, required this.onSplit, this.narrow = false, this.onExpand});

  final bool split;
  final ValueChanged<bool> onSplit;
  final bool narrow;

  /// 欄寬不足 600px 時以寬浮層展開左右對照。
  final VoidCallback? onExpand;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final canExpand = narrow && onExpand != null && MediaQuery.sizeOf(context).width / k >= splitMinWidth + 64;
    final hint = narrow ? (canExpand ? '当前栏宽不足 600px，点击将以宽浮层左右对照查看' : '当前宽度不足 600px，需拖宽面板以启用左右对照') : null;
    return InspIconButton(
      icon: TapIcon.columns2,
      label: '左右对照',
      hint: hint,
      small: true,
      on: split && !narrow,
      onTap: () {
        if (narrow) {
          if (canExpand) {
            onExpand!();
            return;
          }
          if (onExpand != null) {
            showToast(context, '当前窗口宽度不足 600px，无法左右对照', close: '关闭提示');
            return;
          }
          final next = !split;
          onSplit(next);
          if (next) {
            showToast(context, '已开启左右对照，当前栏宽不足 600px 时仍上下排列', close: '关闭提示');
          }
          return;
        }
        onSplit(!split);
      },
    );
  }
}

class DiffView extends StatelessWidget {
  const DiffView({
    super.key,
    required this.hunks,
    this.truncated = false,
    this.split = false,
    this.wrap = true,
    this.hunkBar,
    this.onLine,
    this.lineTitle = '引用这一行到输入框',
    this.below = const {},
    this.text,
  });

  final List<Hunk> hunks;
  final bool truncated;
  final bool split;

  /// 為 true 時長行自動折行；為 false 時改為橫向捲動（單行不折行）。
  final bool wrap;

  /// 畫在每一段上方的一列（「撤销这段」）。
  final Widget Function(Hunk hunk, int index)? hunkBar;

  /// 點行號（觸控端亦支援點擊程式碼行體）。
  final ValueChanged<DiffRow>? onLine;

  /// 行號的說明（無障礙；網頁端的 title）。
  final String lineTitle;

  /// 畫在某一行下面的東西（評論、正在寫的評論），鍵是那一行的 key。
  final Map<String, List<Widget>> below;

  /// 換掉一行的字（對話內搜尋的標示）：給那一行、字的樣式與原本畫的字；沒給時照原本畫。
  final DiffText? text;

  /// 獨立可捲動面板中超過此條目數時自動切換為按需虛擬化清單，避免大檔案一次建構數千列。
  static const virtualizeThreshold = 80;

  /// 估算展開後的扁平條目數（供獨立捲動面板決定是否啟用虛擬化）。
  static int estimateItemCount(
    List<Hunk> hunks, {
    bool split = false,
    bool hasHunkBar = false,
    bool truncated = false,
    Map<String, List<Widget>> below = const {},
  }) {
    var count = truncated ? 1 : 0;
    for (final (index, hunk) in hunks.indexed) {
      if (index > 0) count++;
      if (hasHunkBar) count++;
      if (split) {
        for (final row in splitRows(hunk, index)) {
          count++;
          for (final key in {?row.left?.row.key, ?row.right?.row.key}) {
            count += below[key]?.length ?? 0;
          }
        }
      } else {
        for (final row in hunkRows(hunk, index)) {
          count += 1 + (below[row.key]?.length ?? 0);
        }
      }
    }
    return count;
  }

  /// 建立延遲實例化的扁平條目列表（供虛擬化捲動容器逐列按需建構）。
  List<WidgetBuilder> buildItemBuilders(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final items = <WidgetBuilder>[];
    for (final (index, hunk) in hunks.indexed) {
      if (index > 0) items.add((_) => _Dashed(color: c.border, width: 1 * k));
      if (hunkBar case final barBuilder?) {
        items.add((_) => SelectionContainer.disabled(child: barBuilder(hunk, index)));
      }
      if (split) {
        for (final row in splitRows(hunk, index)) {
          items.add(
            (_) => _DiffSplitRow(
              dividerWidth: 1 * k,
              dividerColor: c.border,
              left: _Side(cell: row.left, sign: '-', onLine: onLine, title: lineTitle, below: below, text: text),
              right: _Side(cell: row.right, sign: '+', onLine: onLine, title: lineTitle, below: below, text: text),
            ),
          );
          for (final key in {?row.left?.row.key, ?row.right?.row.key}) {
            if (below[key] case final attached?) {
              for (final card in attached) {
                items.add((_) => card);
              }
            }
          }
        }
      } else if (wrap) {
        for (final row in hunkRows(hunk, index)) {
          items.add(
            (_) => _Line(
              row: row,
              number: row.number,
              tone: row.sign,
              onLine: onLine,
              title: lineTitle,
              marked: below.containsKey(row.key),
              text: text,
              wrap: true,
            ),
          );
          if (below[row.key] case final attached?) {
            for (final card in attached) {
              items.add((_) => card);
            }
          }
        }
      } else {
        for (final widget in _buildUnifiedHunk(hunk, index)) {
          items.add((_) => widget);
        }
      }
    }
    if (truncated) {
      items.add(
        (_) => SelectionContainer.disabled(
          child: Container(
            color: c.surface,
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 4 * k),
            child: Text('改动较多，只显示前面一部分', style: TapText.sans(10.6786, height: 16, color: c.mutedFg)),
          ),
        ),
      );
    }
    return items;
  }

  /// 獨立可捲動面板專用虛擬化視圖：以 [ListView.builder] 按需建構每一列並維持外框圓角與跨行選字。
  Widget buildVirtualizedScrollView(
    BuildContext context, {
    ScrollController? controller,
    EdgeInsetsGeometry padding = EdgeInsets.zero,
    List<Widget> trailing = const [],
  }) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final builders = buildItemBuilders(context);
    final diffCount = builders.length;
    final totalCount = diffCount + trailing.length;
    final borderSide = BorderSide(color: c.border, width: 1 * k);
    final radius = Radius.circular(TapSizes.radiusSm * k);
    return _DiffSelectionHost(
      child: ListView.builder(
        controller: controller,
        padding: padding,
        itemCount: totalCount,
        itemBuilder: (context, index) {
          if (index >= diffCount) {
            return SelectionContainer.disabled(child: trailing[index - diffCount]);
          }
          final isFirst = index == 0;
          final isLast = index == diffCount - 1;
          final child = builders[index](context);
          final borderRadius = BorderRadius.only(
            topLeft: isFirst ? radius : Radius.zero,
            topRight: isFirst ? radius : Radius.zero,
            bottomLeft: isLast ? radius : Radius.zero,
            bottomRight: isLast ? radius : Radius.zero,
          );
          return Container(
            clipBehavior: isFirst || isLast ? Clip.antiAlias : Clip.none,
            decoration: BoxDecoration(
              border: Border(
                top: isFirst ? borderSide : BorderSide.none,
                left: borderSide,
                right: borderSide,
                bottom: isLast ? borderSide : BorderSide.none,
              ),
              borderRadius: isFirst || isLast ? borderRadius : null,
            ),
            child: child,
          );
        },
      ),
    );
  }

  List<Widget> _buildUnifiedHunk(Hunk hunk, int index) {
    final rows = hunkRows(hunk, index);
    if (wrap) {
      return [
        for (final row in rows) ...[
          _Line(
            row: row,
            number: row.number,
            tone: row.sign,
            onLine: onLine,
            title: lineTitle,
            marked: below.containsKey(row.key),
            text: text,
            wrap: true,
          ),
          ...?below[row.key],
        ],
      ];
    }
    // 橫向捲動模式：將不含下方插入卡片的連續程式碼列合成一塊橫向可捲動區；評論卡／編輯框維持可視寬度不隨程式碼橫移。
    final widgets = <Widget>[];
    var slice = <DiffRow>[];
    void flush() {
      if (slice.isEmpty) return;
      final chunk = slice;
      slice = [];
      widgets.add(
        LayoutBuilder(
          builder: (context, box) => SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: box.maxWidth),
              child: IntrinsicWidth(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final row in chunk)
                      _Line(
                        row: row,
                        number: row.number,
                        tone: row.sign,
                        onLine: onLine,
                        title: lineTitle,
                        marked: below.containsKey(row.key),
                        text: text,
                        wrap: false,
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    for (final row in rows) {
      slice.add(row);
      final attached = below[row.key];
      if (attached != null && attached.isNotEmpty) {
        flush();
        widgets.addAll(attached);
      }
    }
    flush();
    return widgets;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return _DiffSelectionHost(
      child: Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          border: Border.all(color: c.border, width: 1 * k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (index, hunk) in hunks.indexed) ...[
              if (index > 0) _Dashed(color: c.border, width: 1 * k),
              if (hunkBar?.call(hunk, index) case final bar?) SelectionContainer.disabled(child: bar),
              if (split)
                for (final row in splitRows(hunk, index)) ...[
                  _DiffSplitRow(
                    dividerWidth: 1 * k,
                    dividerColor: c.border,
                    left: _Side(cell: row.left, sign: '-', onLine: onLine, title: lineTitle, below: below, text: text),
                    right: _Side(
                      cell: row.right,
                      sign: '+',
                      onLine: onLine,
                      title: lineTitle,
                      below: below,
                      text: text,
                    ),
                  ),
                  // 沒變的行兩邊是同一行：只畫一次。
                  for (final key in {?row.left?.row.key, ?row.right?.row.key}) ...?below[key],
                ]
              else
                ..._buildUnifiedHunk(hunk, index),
            ],
            if (truncated)
              SelectionContainer.disabled(
                child: Container(
                  color: c.surface,
                  padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 4 * k),
                  child: Text('改动较多，只显示前面一部分', style: TapText.sans(10.6786, height: 16, color: c.mutedFg)),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 若外層尚未包 [SelectionArea]（例如獨立的右側欄 Diff），補一層可劃詞複製的選取區並避開 Tab 焦點順序；
/// 同時在多行程式碼逐列選取時以換行符串接複製文字，避免多行併成一行。
class _DiffSelectionHost extends StatefulWidget {
  const _DiffSelectionHost({required this.child});

  final Widget child;

  @override
  State<_DiffSelectionHost> createState() => _DiffSelectionHostState();
}

class _DiffSelectionHostState extends State<_DiffSelectionHost> {
  final _focus = FocusNode(debugLabel: 'diff-selection', skipTraversal: true);
  final _delegate = _DiffLineJoinDelegate();

  @override
  void dispose() {
    _delegate.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final joined = SelectionContainer(delegate: _delegate, child: widget.child);
    if (SelectionContainer.maybeOf(context) != null) return joined;
    return SelectionArea(focusNode: _focus, child: joined);
  }
}

class _DiffLineJoinDelegate extends StaticSelectionContainerDelegate {
  @override
  void add(Selectable selectable) {
    super.add(selectable);
    _ensureFrame();
  }

  @override
  void didChangeSelectables() {
    super.didChangeSelectables();
    _ensureFrame();
  }

  void _ensureFrame() {
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      SchedulerBinding.instance.scheduleFrame();
    }
  }

  @override
  SelectedContent? getSelectedContent() {
    final out = StringBuffer();
    var any = false;
    for (final selectable in selectables) {
      final content = selectable.getSelectedContent();
      if (content == null) continue;
      if (any) out.write('\n');
      out.write(content.plainText);
      any = true;
    }
    return any ? SelectedContent(plainText: out.toString()) : null;
  }
}

/// 換掉 diff 裡一行的字：那一行、字的樣式、原本畫的字。
typedef DiffText = Widget Function(BuildContext context, DiffRow row, TextStyle style, Widget plain);

/// 一行（或並排的一邊）：行號欄（3.4em：12×縮放的字是 37.9）與內容。[tone] 是 '+'、'-' 或 ' '。
class _Line extends StatelessWidget {
  const _Line({
    required this.row,
    required this.number,
    required this.tone,
    required this.title,
    this.onLine,
    this.marked = false,
    this.text,
    this.wrap = true,
  });

  final DiffRow row;
  final int number;
  final String tone;
  final ValueChanged<DiffRow>? onLine;
  final String title;

  /// 這一行下面有評論：行號是品牌色、加粗。
  final bool marked;
  final DiffText? text;
  final bool wrap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    const transparent = Color(0x00000000);
    final background = switch (tone) {
      '+' => mix(c.hlAdd, 0.10, transparent),
      '-' => mix(c.hlDel, 0.09, transparent),
      _ => null,
    };
    final numberBackground = switch (tone) {
      '+' => mix(c.hlAdd, 0.15, transparent),
      '-' => mix(c.hlDel, 0.14, transparent),
      _ => c.surface,
    };
    final numberColor = switch (tone) {
      '+' => c.hlAdd,
      '-' => c.hlDel,
      _ => c.mutedFg,
    };
    const size = 11.1429;
    const line = size * 1.5;
    final num = Container(
      width: size * 3.4,
      color: numberBackground,
      padding: EdgeInsets.symmetric(horizontal: 6 * k),
      alignment: Alignment.topRight,
      // 行號不能選字（`.diff-num` 的 user-select: none）。
      child: SelectionContainer.disabled(
        child: CssLines(
          lineHeight: line,
          child: Text(
            '$number',
            style: TapText.mono(
              size,
              height: line,
              color: marked ? c.brand : numberColor,
              weight: marked ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
    final gutter = onLine == null
        ? num
        : TouchHitPad(
            enabled: touch,
            minWidth: 40,
            minHeight: 32,
            child: FocusTap(
              onTap: () => onLine!(row),
              unit: k,
              child: Semantics(
                container: true,
                button: true,
                label: '$title $number',
                onTap: () => onLine!(row),
                excludeSemantics: true,
                child: NoSelectTap(behavior: HitTestBehavior.opaque, onTap: () => onLine!(row), child: num),
              ),
            ),
          );
    final style = TapText.mono(size, height: line, color: c.fg);
    final plain = Text(row.code.isEmpty ? ' ' : row.code, softWrap: wrap, maxLines: wrap ? null : 1, style: style);
    Widget codeContent = Padding(
      padding: EdgeInsets.symmetric(horizontal: 8 * k),
      child: CssLines(lineHeight: line, child: text?.call(context, row, style, plain) ?? plain),
    );
    // 手機／觸控端點擊程式碼行體亦可觸發批注／引用，同時不阻斷長按選字複製。
    if (onLine != null && touch) {
      codeContent = GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () => onLine!(row),
        child: codeContent,
      );
    }
    if (!wrap) {
      return Container(
        color: background,
        child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [gutter, codeContent]),
      );
    }
    return Container(
      color: background,
      // 單趟先量右側折行程式碼高度、再一次撐滿左側固定寬度行號槽，取代逐列 IntrinsicHeight 的雙趟高度探測。
      child: _DiffWrappedLine(gutterWidth: size * 3.4, gutter: gutter, code: codeContent),
    );
  }
}

class _DiffBoxParentData extends ContainerBoxParentData<RenderBox> {}

/// 單趟排版的折行 Diff 列：先以扣除行號欄後的精確寬度排版右側程式碼，再以該高度直接拉齊左側固定寬度行號槽。
class _DiffWrappedLine extends MultiChildRenderObjectWidget {
  _DiffWrappedLine({required this.gutterWidth, required Widget gutter, required Widget code})
    : super(children: [gutter, code]);

  final double gutterWidth;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderDiffWrappedLine(gutterWidth: gutterWidth);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderDiffWrappedLine).gutterWidth = gutterWidth;
  }
}

class _RenderDiffWrappedLine extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _DiffBoxParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _DiffBoxParentData> {
  _RenderDiffWrappedLine({required this._gutterWidth});

  double _gutterWidth;
  set gutterWidth(double value) {
    if (_gutterWidth == value) return;
    _gutterWidth = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _DiffBoxParentData) child.parentData = _DiffBoxParentData();
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    final gutter = firstChild;
    final code = gutter == null ? null : childAfter(gutter);
    return _gutterWidth + (code?.getMinIntrinsicWidth(height) ?? 0);
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final gutter = firstChild;
    final code = gutter == null ? null : childAfter(gutter);
    return _gutterWidth + (code?.getMaxIntrinsicWidth(height) ?? 0);
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    final gutter = firstChild;
    final code = gutter == null ? null : childAfter(gutter);
    final cWidth = math.max(0.0, width - _gutterWidth);
    return math.max(gutter?.getMinIntrinsicHeight(_gutterWidth) ?? 0, code?.getMinIntrinsicHeight(cWidth) ?? 0);
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    final gutter = firstChild;
    final code = gutter == null ? null : childAfter(gutter);
    final cWidth = math.max(0.0, width - _gutterWidth);
    return math.max(gutter?.getMaxIntrinsicHeight(_gutterWidth) ?? 0, code?.getMaxIntrinsicHeight(cWidth) ?? 0);
  }

  @override
  void performLayout() {
    final gutter = firstChild;
    final code = gutter == null ? null : childAfter(gutter);
    if (gutter == null || code == null) {
      size = constraints.smallest;
      return;
    }
    final gWidth = math.min(_gutterWidth, constraints.maxWidth);
    final cWidth = math.max(0.0, constraints.maxWidth - gWidth);
    final rowHeight = math.max(constraints.minHeight, code.getMaxIntrinsicHeight(cWidth));
    gutter.layout(
      BoxConstraints(minWidth: 0, maxWidth: double.infinity, minHeight: rowHeight, maxHeight: rowHeight),
      parentUsesSize: true,
    );
    final actualCWidth = math.max(0.0, constraints.maxWidth - gutter.size.width);
    code.layout(
      BoxConstraints(minWidth: actualCWidth, maxWidth: actualCWidth, minHeight: rowHeight, maxHeight: rowHeight),
      parentUsesSize: true,
    );
    final finalHeight = math.max(rowHeight, math.max(gutter.size.height, code.size.height));
    (gutter.parentData! as _DiffBoxParentData).offset = Offset.zero;
    (code.parentData! as _DiffBoxParentData).offset = Offset(gutter.size.width, 0);
    size = constraints.constrain(Size(gutter.size.width + code.size.width, finalHeight));
  }

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

/// 單趟排版的左右對照列：平分左右兩欄寬度並對齊較高一側，中線直接以畫布繪製，省去 IntrinsicHeight 的高度探測。
class _DiffSplitRow extends MultiChildRenderObjectWidget {
  _DiffSplitRow({required this.dividerWidth, required this.dividerColor, required Widget left, required Widget right})
    : super(children: [left, right]);

  final double dividerWidth;
  final Color dividerColor;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderDiffSplitRow(dividerWidth: dividerWidth, dividerColor: dividerColor);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderDiffSplitRow)
      ..dividerWidth = dividerWidth
      ..dividerColor = dividerColor;
  }
}

class _RenderDiffSplitRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _DiffBoxParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _DiffBoxParentData> {
  _RenderDiffSplitRow({required this._dividerWidth, required this._dividerColor});

  double _dividerWidth;
  set dividerWidth(double value) {
    if (_dividerWidth == value) return;
    _dividerWidth = value;
    markNeedsLayout();
  }

  Color _dividerColor;
  set dividerColor(Color value) {
    if (_dividerColor == value) return;
    _dividerColor = value;
    markNeedsPaint();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _DiffBoxParentData) child.parentData = _DiffBoxParentData();
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    final left = firstChild;
    final right = left == null ? null : childAfter(left);
    return (left?.getMinIntrinsicWidth(height) ?? 0) + _dividerWidth + (right?.getMinIntrinsicWidth(height) ?? 0);
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final left = firstChild;
    final right = left == null ? null : childAfter(left);
    return (left?.getMaxIntrinsicWidth(height) ?? 0) + _dividerWidth + (right?.getMaxIntrinsicWidth(height) ?? 0);
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    final left = firstChild;
    final right = left == null ? null : childAfter(left);
    final sideW = math.max(0.0, (width - _dividerWidth) / 2.0);
    return math.max(left?.getMinIntrinsicHeight(sideW) ?? 0, right?.getMinIntrinsicHeight(sideW) ?? 0);
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    final left = firstChild;
    final right = left == null ? null : childAfter(left);
    final sideW = math.max(0.0, (width - _dividerWidth) / 2.0);
    return math.max(left?.getMaxIntrinsicHeight(sideW) ?? 0, right?.getMaxIntrinsicHeight(sideW) ?? 0);
  }

  @override
  void performLayout() {
    final left = firstChild;
    final right = left == null ? null : childAfter(left);
    if (left == null || right == null) {
      size = constraints.smallest;
      return;
    }
    final divW = math.min(_dividerWidth, constraints.maxWidth);
    final free = math.max(0.0, constraints.maxWidth - divW);
    final leftW = free / 2.0;
    final rightW = free - leftW;
    final rowHeight = math.max(
      constraints.minHeight,
      math.max(left.getMaxIntrinsicHeight(leftW), right.getMaxIntrinsicHeight(rightW)),
    );
    left.layout(BoxConstraints.tightFor(width: leftW, height: rowHeight), parentUsesSize: true);
    right.layout(BoxConstraints.tightFor(width: rightW, height: rowHeight), parentUsesSize: true);
    (left.parentData! as _DiffBoxParentData).offset = Offset.zero;
    (right.parentData! as _DiffBoxParentData).offset = Offset(leftW + divW, 0);
    size = constraints.constrain(Size(leftW + divW + rightW, rowHeight));
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final left = firstChild;
    if (left == null) return;
    final right = childAfter(left);
    context.paintChild(left, offset);
    if (_dividerWidth > 0 && size.height > 0) {
      final divW = math.min(_dividerWidth, size.width);
      context.canvas.drawRect(
        Rect.fromLTWH(offset.dx + left.size.width, offset.dy, divW, size.height),
        Paint()..color = _dividerColor,
      );
    }
    if (right != null) {
      final rightData = right.parentData! as _DiffBoxParentData;
      context.paintChild(right, offset + rightData.offset);
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

/// 並排的一邊：沒有東西時是斜線底的空格。
class _Side extends StatelessWidget {
  const _Side({
    required this.cell,
    required this.sign,
    required this.title,
    required this.below,
    this.onLine,
    this.text,
  });

  final SplitSide? cell;
  final String sign;
  final ValueChanged<DiffRow>? onLine;
  final String title;
  final Map<String, List<Widget>> below;
  final DiffText? text;

  @override
  Widget build(BuildContext context) {
    final cell = this.cell;
    if (cell == null) {
      final c = TapTheme.colorsOf(context);
      return CustomPaint(painter: _Hatch(mix(c.border, 0.55, const Color(0x00000000))));
    }
    return _Line(
      row: cell.row,
      number: cell.number,
      tone: cell.row.sign == sign ? sign : ' ',
      onLine: onLine,
      title: title,
      marked: below.containsKey(cell.row.key),
      text: text,
    );
  }
}

/// 斜線底（`repeating-linear-gradient(135deg, transparent 0 6px, … 6px 7px)`）。
class _Hatch extends CustomPainter {
  _Hatch(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    // 每 7（斜著量）一條，135 度。
    const step = 7 * 1.4142;
    for (var x = -size.height; x < size.width + size.height; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x + size.height, size.height), paint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Hatch old) => old.color != color;
}

/// 區塊之間的虛線（`border-top: 1px dashed`）。
class _Dashed extends StatelessWidget {
  const _Dashed({required this.color, required this.width});

  final Color color;
  final double width;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: width,
    child: CustomPaint(painter: _DashPainter(color, width)),
  );
}

class _DashPainter extends CustomPainter {
  _DashPainter(this.color, this.width);

  final Color color;
  final double width;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = width;
    for (var x = 0.0; x < size.width; x += width * 6) {
      canvas.drawLine(Offset(x, width / 2), Offset(x + width * 3, width / 2), paint);
    }
  }

  @override
  bool shouldRepaint(_DashPainter old) => old.color != color || old.width != width;
}

/// 一段改動上方的一列（HunkBar）：從第幾行起、「撤销这段」。撤銷前先問一次（CLI 還在改檔案時多提醒一句）；後端照畫面上
/// 這一段比對，檔案又改過就不動，錯誤寫在這一列上。
class HunkBar extends StatefulWidget {
  const HunkBar({super.key, required this.start, required this.working, required this.agent, required this.onRevert});

  /// 這一段在改動後的檔案裡從第幾行起。
  final int start;
  final bool working;
  final String agent;

  /// 撤銷：成功傳回 null，失敗傳回原因。
  final Future<String?> Function() onRevert;

  @override
  State<HunkBar> createState() => _HunkBarState();
}

enum _HunkStep { idle, confirm, busy }

class _HunkBarState extends State<HunkBar> {
  var _step = _HunkStep.idle;
  var _error = '';

  Future<void> _revert() async {
    setState(() {
      _step = _HunkStep.busy;
      _error = '';
    });
    final failed = await widget.onRevert();
    if (!mounted) return;
    setState(() {
      _step = _HunkStep.idle;
      if (failed != null) _error = failed;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    final idle = _step == _HunkStep.idle;
    return Container(
      constraints: const BoxConstraints(minHeight: 30 * 13 / 14),
      padding: EdgeInsets.fromLTRB(10 * k, 2 * k, 4 * k, 2 * k),
      decoration: BoxDecoration(
        color: idle ? c.surface : c.warningSoft,
        border: Border(
          bottom: BorderSide(color: c.border, width: 1 * k),
        ),
      ),
      child: idle
          ? Row(
              children: [
                Expanded(
                  child: _error.isNotEmpty
                      ? Semantics(
                          liveRegion: true,
                          child: Text(
                            _error,
                            style: style.copyWith(color: c.destructive, fontWeight: tapWeight(FontWeight.w500)),
                          ),
                        )
                      : Text('第 ${widget.start} 行起', style: style),
                ),
                SizedBox(width: 6 * k),
                // `.diff-hunk-bar .text-button`：左右內距 6、圖示 13（CSS 像素）。
                TapTextButton(
                  label: '撤销这段',
                  icon: TapIcon.undo2,
                  iconSize: 13 * k,
                  padding: 6 * k,
                  size: 11.1429,
                  height: 26 * 13 / 14,
                  onPressed: () => setState(() {
                    _error = '';
                    _step = _HunkStep.confirm;
                  }),
                ),
              ],
            )
          : Semantics(
              label: '撤销这段改动',
              explicitChildNodes: true,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.working
                          ? '${widget.agent.isEmpty ? 'CLI' : widget.agent} 还在改文件，撤销可能跟它接下来的改动冲突。撤销这段？'
                          : '把这一段恢复成提交时的样子？',
                      style: style.copyWith(color: c.fg2),
                    ),
                  ),
                  SizedBox(width: 6 * k),
                  TapButton(
                    label: '取消',
                    small: true,
                    onPressed: _step == _HunkStep.busy ? null : () => setState(() => _step = _HunkStep.idle),
                  ),
                  SizedBox(width: 6 * k),
                  DangerButton(
                    label: '撤销',
                    armKey: widget.start,
                    onPressed: () {
                      if (_step != _HunkStep.busy) _revert();
                    },
                  ),
                ],
              ),
            ),
    );
  }
}
