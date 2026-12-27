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
import 'dart:typed_data' show Float64List;

import 'package:flutter/rendering.dart'
    show
        BoxHitTestResult,
        BoxParentData,
        ContainerBoxParentData,
        ContainerRenderObjectMixin,
        RenderBox,
        RenderBoxContainerDefaultsMixin,
        RenderSliverMultiBoxAdaptor,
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
import '../../ui/scroll_selection.dart';
import '../../ui/seek_list.dart';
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

  /// 攤平成一列一個條目（供虛擬化捲動容器逐列按需建構）。
  List<_DiffItem> _items(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final items = <_DiffItem>[];
    void attach(String key) {
      for (final (at, card) in (below[key] ?? const <Widget>[]).indexed) {
        items.add(_DiffItem.card(card, 'below:$key:$at'));
      }
    }

    for (final (index, hunk) in hunks.indexed) {
      if (index > 0) items.add(_DiffItem('gap:$index', (_) => _Dashed(color: c.border, width: 1 * k)));
      if (hunkBar case final barBuilder?) {
        items.add(_DiffItem('bar:$index', (_) => SelectionContainer.disabled(child: barBuilder(hunk, index))));
      }
      if (split) {
        for (final row in splitRows(hunk, index)) {
          final (left, right) = (row.left?.row, row.right?.row);
          items.add(
            _DiffItem(
              '${left?.key}|${right?.key}',
              (_) => _DiffSplitRow(
                dividerWidth: 1 * k,
                dividerColor: c.border,
                left: _Side(cell: row.left, sign: '-', onLine: onLine, title: lineTitle, below: below, text: text),
                right: _Side(cell: row.right, sign: '+', onLine: onLine, title: lineTitle, below: below, text: text),
              ),
              rows: [?left?.key, ?right?.key],
              texts: [if (left != null) _shownCode(left), if (right != null) _shownCode(right)],
            ),
          );
          for (final key in {?left?.key, ?right?.key}) {
            attach(key);
          }
        }
        continue;
      }
      for (final row in hunkRows(hunk, index)) {
        items.add(
          _DiffItem(
            row.key,
            (_) => _Line(
              row: row,
              number: row.number,
              tone: row.sign,
              onLine: onLine,
              title: lineTitle,
              marked: below.containsKey(row.key),
              text: text,
            ),
            rows: [row.key],
            texts: [_shownCode(row)],
          ),
        );
        attach(row.key);
      }
    }
    if (truncated) {
      items.add(
        _DiffItem(
          'more',
          (_) => SelectionContainer.disabled(
            child: Container(
              color: c.surface,
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 4 * k),
              child: Text('改动较多，只显示前面一部分', style: TapText.sans(10.6786, height: 16, color: c.mutedFg)),
            ),
          ),
        ),
      );
    }
    return items;
  }

  /// 獨立可捲動面板專用虛擬化視圖：按需建構每一列並維持外框圓角；選取與複製照完整的內容（見 [LazySelectionDelegate]）。
  /// 橫向捲動（[wrap] 為 false）時每一段是一整塊，不走這條路徑。[document] 是哪一份改動，換了一份就清除選取。
  Widget buildVirtualizedScrollView(
    BuildContext context, {
    ScrollController? controller,
    EdgeInsetsGeometry padding = EdgeInsets.zero,
    List<Widget> trailing = const [],
    DiffListController? list,
    Object? document,
  }) {
    assert(wrap || split);
    final items = _items(context);
    return _DiffSelectionArea(
      child: _DiffList(
        // 兩種排法的列不同，換了就重新建一份，從原來看的那一行開始排。
        key: ValueKey(split),
        items: [
          ...items,
          for (final (at, widget) in trailing.indexed)
            _DiffItem(widget.key ?? 'after:$at', (_) => SelectionContainer.disabled(child: widget)),
        ],
        framed: items.length,
        controller: controller,
        padding: padding,
        list: list,
        document: document,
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

/// 一行畫在畫面上的字：空行是一個空白，選取時看得到、複製時佔一行。
String _shownCode(DiffRow row) => row.code.isEmpty ? ' ' : row.code;

/// 掛在某一行下面、選得到字的東西（評論卡片）。大型改動裡還沒建出來時，複製照 [copyTexts]：跟畫面上的字一致，由上到下一段一個。
abstract interface class DiffAttachment implements Widget {
  List<String> get copyTexts;
}

/// 虛擬清單的一個條目。
class _DiffItem {
  const _DiffItem(this.id, this.build, {this.rows = const [], this.texts = const []});

  _DiffItem.card(Widget card, String id)
    : this(card.key ?? id, (_) => card, texts: card is DiffAttachment ? card.copyTexts : const []);

  /// 前面多了或少了評論時，照它認回同一個條目。
  final Object id;
  final WidgetBuilder build;

  /// 裡面是哪幾行程式碼（[DiffRow.key]）。
  final List<String> rows;

  /// 裡面選得到的每一段字。
  final List<String> texts;
}

class _DiffTexts implements LazySelectionText {
  const _DiffTexts(this.items);

  final List<_DiffItem> items;

  @override
  int get length => items.length;

  @override
  List<String> textsAt(int index) => items[index].texts;

  @override
  Object idAt(int index) => items[index].id;
}

/// 每一個條目的高度：排過的照排出來的，還沒排過的照排過的平均。
class _DiffExtents implements SeekExtents {
  _DiffExtents(this._items) : _heights = _unknown(_items.length);

  static Float64List _unknown(int length) => Float64List(length)..fillRange(0, length, double.nan);

  List<_DiffItem> _items;
  Float64List _heights;
  double? _width;
  Float64List _sums = Float64List(1);
  var _dirty = true;

  void update(List<_DiffItem> items, double width) {
    if (_width == width && identical(_items, items)) return;
    final old = _items;
    if (_width != width) {
      // 寬度變了，折行跟著變，排過的都不算。
      _heights = _unknown(items.length);
    } else if (old.length != items.length || old.indexed.any((entry) => entry.$2.id != items[entry.$1].id)) {
      final known = {for (final (at, item) in old.indexed) item.id: _heights[at]};
      _heights = _unknown(items.length);
      for (final (at, item) in items.indexed) {
        _heights[at] = known[item.id] ?? double.nan;
      }
    }
    _items = items;
    _width = width;
    _dirty = true;
  }

  @override
  void measured(int index, double extent) {
    if (index >= _heights.length || _heights[index] == extent) return;
    _heights[index] = extent;
    _dirty = true;
  }

  @override
  double before(int index) {
    if (_dirty) {
      _dirty = false;
      var (total, count) = (0.0, 0);
      for (final height in _heights) {
        if (height.isNaN) continue;
        total += height;
        count++;
      }
      final average = count == 0 ? 18.0 : total / count;
      _sums = Float64List(_heights.length + 1);
      for (final (at, height) in _heights.indexed) {
        _sums[at + 1] = _sums[at] + (height.isNaN ? average : height);
      }
    }
    return _sums[index.clamp(0, _heights.length)];
  }
}

/// 畫面最上面看得到的那一行程式碼（[DiffRow.key]），它的頂端離捲動區頂端多遠。
typedef _DiffPlace = ({String row, double top});

/// 從外面操作 diff 的捲動：把虛擬清單裡的某個條目排出來（點托盤裡的評論），換一種排法時停在原來看的那一行。
class DiffListController {
  _DiffListState? _list;

  /// 正在換排法：這一格排出來時要放回原處的那一行。
  _DiffPlace? _held;

  /// 上一次換完排法時放回的那一行、[Object] 是哪一份改動、換完捲到哪裡。
  ({Object document, _DiffPlace place, double pixels})? _settled;

  /// 剛建出來的虛擬清單從哪裡開始捲。
  var _start = 0.0;

  /// 換排法（折行、左右對照）之前呼叫，這時上一次的畫面還在：記下最上面看得到的那一行。兩種排法的高度不同，沿用捲動的距離會
  /// 差很多。要在新的排法排版的同一格呼叫；[scroll] 用 [DiffScrollController]，畫出來之前就放回原處。
  void hold(ScrollController scroll, Object document) {
    if (scroll.positions.length != 1) return;
    final position = scroll.position;
    final last = _settled;
    // 換完之後沒有捲動過：沿用同一行，換回來就是原來的位置，不會越換越偏。
    final place = last != null && last.document == document && (last.pixels - position.pixels).abs() < 0.5
        ? last.place
        : _topRow(position);
    if (place == null) return;
    _held = place;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _held = null;
      _start = 0;
      _settled = scroll.positions.length == 1
          ? (document: document, place: place, pixels: scroll.position.pixels)
          : null;
    });
  }

  /// 照建出來的順序走過每一行程式碼，[visit] 傳回 false 時停下。
  static void _eachLine(ScrollPosition position, bool Function(Element line, _Line widget) visit) {
    var on = true;
    void walk(Element element) {
      if (!on) return;
      if (element.widget case final _Line line) {
        on = visit(element, line);
      } else {
        element.visitChildren(walk);
      }
    }

    (position.context.notificationContext! as Element).visitChildren(walk);
  }

  /// [line] 的頂端在捲動內容的哪裡。排版途中也會問，那時還不能照轉換矩陣量（橫向捲動的拉伸效果要用到自己的尺寸），只加總
  /// 每一層的位移。
  static double _offsetOf(ScrollPosition position, Element line) {
    final area = position.context.notificationContext!.findRenderObject();
    var offset = 0.0;
    for (var node = line.renderObject; node != null && node != area; node = node.parent) {
      final parent = node.parent;
      if (node.parentData case final BoxParentData data) {
        offset += data.offset.dy;
      } else if (parent is RenderSliverMultiBoxAdaptor) {
        return offset + parent.constraints.precedingScrollExtent + parent.childScrollOffset(node)!;
      }
    }
    return offset;
  }

  static _DiffPlace? _topRow(ScrollPosition position) {
    _DiffPlace? found;
    _eachLine(position, (line, widget) {
      final top = _offsetOf(position, line) - position.pixels;
      // 只露出不到半行字的算看不到：那一行換完可能變高，會把真正在看的往下推。
      final half = _codeLine * cssPx(line) / 2;
      if (top + (line.renderObject! as RenderBox).size.height < half) return true;
      // 折成好幾行的一行只剩後面幾行看得到時，換完把整行露出來；只切掉不到半行的照原樣。
      found = (row: widget.row.key, top: top > -half ? top : 0);
      return false;
    });
    return found;
  }

  /// 要放回原處的那一行排在 [position] 的哪裡；沒有在換排法、那一行沒有建出來時是 null。
  double? _settle(ScrollPosition position) {
    final held = _held;
    if (held == null) return null;
    double? pixels;
    _eachLine(position, (line, widget) {
      if (widget.row.key != held.row) return true;
      pixels = _offsetOf(position, line) - held.top;
      return false;
    });
    return pixels;
  }

  /// 把 key 或識別是 [id] 的條目排到畫面裡，下一格就建得出來。它已經建出來、沒有這個條目、或整份都建出來的小型改動時不必排，
  /// 傳回 false。
  bool reveal(Object id) => _list?._reveal(id) ?? false;
}

/// 看 diff 的捲動區用的：配合 [DiffListController.hold]，換排法時在畫出來之前就把原來看的那一行放回原處。
class DiffScrollController extends ScrollController {
  DiffScrollController(this._list, {super.initialScrollOffset});

  final DiffListController _list;

  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics, ScrollContext context, ScrollPosition? oldPosition) =>
      _DiffScrollPosition(
        _list,
        physics: physics,
        context: context,
        initialPixels: _list._start > 0 ? _list._start : initialScrollOffset,
        keepScrollOffset: keepScrollOffset,
        oldPosition: oldPosition,
        debugLabel: debugLabel,
      );
}

class _DiffScrollPosition extends ScrollPositionWithSingleContext {
  _DiffScrollPosition(
    this._list, {
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  final DiffListController _list;

  /// 內容剛排完、還沒畫出來。傳回 false 時清單照新的位置再排一次；整份都建出來的不必再排，直接照新的位置畫。
  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final to = _list._settle(this)?.clamp(minScrollExtent, maxScrollExtent);
    if (to == null || (to - pixels).abs() < 0.5) {
      return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
    }
    correctPixels(to);
    super.applyContentDimensions(minScrollExtent, maxScrollExtent);
    return false;
  }
}

/// 逐列按需建構的清單：前 [framed] 個條目畫在同一個外框裡，後面的接在外框下面。
class _DiffList extends StatefulWidget {
  const _DiffList({
    super.key,
    required this.items,
    required this.framed,
    required this.padding,
    this.controller,
    this.list,
    this.document,
  });

  final List<_DiffItem> items;
  final int framed;
  final EdgeInsetsGeometry padding;
  final ScrollController? controller;
  final DiffListController? list;
  final Object? document;

  @override
  State<_DiffList> createState() => _DiffListState();
}

class _DiffListState extends State<_DiffList> {
  late final _selection = LazySelectionDelegate(_DiffTexts(widget.items));
  late final _extents = _DiffExtents(widget.items);
  final _seek = SeekListController();

  /// 剛建出來、要從 [DiffListController._held] 那一行開始排。
  late var _opening = widget.list?._held;

  @override
  void initState() {
    super.initState();
    widget.list?._list = this;
  }

  /// 換排法時從原來看的那一行開始排：前面的幾千行不必建出來。真正的位置排完版再照那一行校準。
  void _open() {
    final held = _opening;
    _opening = null;
    if (held == null) return;
    final index = widget.items.indexWhere((item) => item.rows.contains(held.row));
    if (index <= 0) return;
    _seek.first = index;
    widget.list!._start = _topPadding + _extents.before(index) - held.top;
  }

  double get _topPadding => widget.padding.resolve(Directionality.of(context)).top;

  @override
  void didUpdateWidget(_DiffList old) {
    super.didUpdateWidget(old);
    if (old.list != widget.list) {
      if (old.list?._list == this) old.list?._list = null;
      widget.list?._list = this;
    }
    _selection.update(_DiffTexts(widget.items), same: old.document == widget.document);
  }

  @override
  void dispose() {
    if (widget.list?._list == this) widget.list?._list = null;
    _selection.dispose();
    super.dispose();
  }

  bool _reveal(Object id) {
    final index = widget.items.indexWhere((item) => item.id == id);
    final controller = widget.controller;
    if (index < 0 || controller == null || !controller.hasClients || !_seek.seek(index)) return false;
    controller.jumpTo(math.min(_topPadding + _extents.before(index), controller.position.maxScrollExtent));
    return true;
  }

  Widget _item(BuildContext context, int index) {
    final item = widget.items[index];
    var child = item.build(context);
    if (index < widget.framed) {
      final c = TapTheme.colorsOf(context);
      final k = cssPx(context);
      final side = BorderSide(color: c.border, width: 1 * k);
      final radius = Radius.circular(TapSizes.radiusSm * k);
      final (first, last) = (index == 0, index == widget.framed - 1);
      child = Container(
        clipBehavior: first || last ? Clip.antiAlias : Clip.none,
        decoration: BoxDecoration(
          border: Border(
            top: first ? side : BorderSide.none,
            left: side,
            right: side,
            bottom: last ? side : BorderSide.none,
          ),
          borderRadius: first || last
              ? BorderRadius.vertical(top: first ? radius : Radius.zero, bottom: last ? radius : Radius.zero)
              : null,
        ),
        child: child,
      );
    }
    if (item.texts.isNotEmpty) child = LazySelectionItem(delegate: _selection, index: index, child: child);
    child = IndexedSemantics(
      index: index,
      child: RepaintBoundary(child: child),
    );
    // 程式碼與評論捲出畫面就回收，選取著的也一樣；其他的可以自己要求留著（正在輸入的評論框，焦點與輸入法不能斷）。
    return item.texts.isEmpty ? AutomaticKeepAlive(child: child) : child;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      _extents.update(widget.items, box.maxWidth);
      _open();
      return LazySelectionArea(
        delegate: _selection,
        child: CustomScrollView(
          controller: widget.controller,
          semanticChildCount: widget.items.length,
          slivers: [
            SliverPadding(
              padding: widget.padding,
              sliver: SeekSliverList(
                controller: _seek,
                extents: _extents,
                delegate: SliverChildBuilderDelegate(
                  _item,
                  childCount: widget.items.length,
                  addAutomaticKeepAlives: false,
                  addRepaintBoundaries: false,
                  addSemanticIndexes: false,
                ),
              ),
            ),
          ],
        ),
      );
    },
  );
}

/// 若外層尚未包 [SelectionArea]（例如獨立的右側欄 Diff），補一層可劃詞複製的選取區並避開 Tab 焦點順序。
class _DiffSelectionArea extends StatefulWidget {
  const _DiffSelectionArea({required this.child});

  final Widget child;

  @override
  State<_DiffSelectionArea> createState() => _DiffSelectionAreaState();
}

class _DiffSelectionAreaState extends State<_DiffSelectionArea> {
  final _focus = FocusNode(debugLabel: 'diff-selection', skipTraversal: true);

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SelectionContainer.maybeOf(context) != null
      ? widget.child
      : SelectionArea(focusNode: _focus, child: widget.child);
}

/// 整份都建出來的 diff：多行程式碼逐列選取時以換行符串接複製文字，避免多行併成一行。
class _DiffSelectionHost extends StatefulWidget {
  const _DiffSelectionHost({required this.child});

  final Widget child;

  @override
  State<_DiffSelectionHost> createState() => _DiffSelectionHostState();
}

class _DiffSelectionHostState extends State<_DiffSelectionHost> {
  final _delegate = _DiffLineJoinDelegate();

  @override
  void dispose() {
    _delegate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _DiffSelectionArea(
    child: SelectionContainer(delegate: _delegate, child: widget.child),
  );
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
    // 兩端沒有選到任何字的那一行不算一行：不然看拖曳經過哪裡，頭尾時有時無多一個換行。
    final lines = [
      for (final selectable in selectables)
        if (selectable.getSelectedContent()?.plainText case final text? when text.isNotEmpty) text,
    ];
    return lines.isEmpty ? null : SelectedContent(plainText: lines.join('\n'));
  }
}

/// 換掉 diff 裡一行的字：那一行、字的樣式、原本畫的字。
typedef DiffText = Widget Function(BuildContext context, DiffRow row, TextStyle style, Widget plain);

/// 程式碼的字級與每一行多高（CSS 像素）。
const _codeSize = 11.1429;
const _codeLine = _codeSize * 1.5;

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
    const size = _codeSize;
    const line = _codeLine;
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
    final plain = Text(_shownCode(row), softWrap: wrap, maxLines: wrap ? null : 1, style: style);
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
