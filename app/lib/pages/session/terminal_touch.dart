// 手機上在終端網格裡選字、拷貝與貼上（提供直覺的觸控選取與系統風格動作列）。照 iOS
// 選字的習慣：
// - 長按（550 毫秒）選起手指下的詞（logic/terminal_selection.dart 的 wordAt：空白、括號、引號隔開，路徑、網址整段，
//   自動折行的接著選），按著繼續拖動以詞為單位延伸，拖到網格上下緣的一列以內時捲動。放開後兩端出現把手（拖動以格為單位
//   調整），選取上方浮出選單：「复制」「粘贴」「复制输出」（字照 Flutter 的選單，跟閱讀版、程式碼編輯器一樣）。長按在空白
//   處不選字，選單浮在手指處（「粘贴」「复制输出」）。
// - 選單與把手畫在最上層（FloatPortal），不拿焦點：直接鍵入時鍵盤留著。捲動、拖把手時選單先收起，停下後再出現；選取捲出
//   網格時選單與那一端的把手不畫。點終端（只收起，不叫出鍵盤）或終端外面就收起選取。
// - iOS 原生版長按與拖把手時有放大鏡（跟程式碼編輯器一樣用 CupertinoTextMagnifier）。
// 滑鼠的拖選與右鍵選單在 terminal_view.dart；閱讀版的字由 SelectionArea 選（選單另加「粘贴」「复制输出」）。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart' show Terminal;

import '../../logic/terminal_fit.dart' show CellSize;
import '../../logic/terminal_selection.dart';
import '../../ui/float_portal.dart';

/// 畫面上的一點落在哪一列、哪一欄：[cell] 為真時是手指下那一格，否則是最近的格線（拖動、把手）。
typedef TerminalPointAt = TerminalSelectionPoint? Function(Offset global, {bool cell});

class TerminalTouchSelection extends StatefulWidget {
  const TerminalTouchSelection({
    super.key,
    required this.selection,
    required this.terminal,
    required this.scroll,
    required this.gridKey,
    required this.cell,
    required this.pointAt,
    required this.onCopy,
    this.onPaste,
    this.onCopyOutput,
    required this.child,
  });

  final TerminalSelection selection;
  final Terminal terminal;

  /// 網格的捲動（[gridKey] 那一塊）。
  final ScrollController scroll;
  final GlobalKey gridKey;

  /// 網格裡一格的寬高（網格自己的座標，鏡像縮放之前）。
  final CellSize cell;
  final TerminalPointAt pointAt;

  /// 「复制」：拷貝選到的字。
  final VoidCallback onCopy;

  /// 「粘贴」：把剪貼簿的字貼進終端；不能輸入（別台拿著輸入權）時 null，選單不列。
  final VoidCallback? onPaste;

  /// 「复制输出」：打開複製整份輸出的那一頁；沒有這一頁（附屬終端）時 null。
  final VoidCallback? onCopyOutput;

  final Widget child;

  @override
  State<TerminalTouchSelection> createState() => TerminalTouchSelectionState();
}

class TerminalTouchSelectionState extends State<TerminalTouchSelection> {
  final _overlay = FloatPortalController(debugLabel: 'terminal-select');
  final _group = Object();
  final _magnifier = MagnifierController();
  final _magnifierInfo = ValueNotifier(MagnifierInfo.empty);

  /// 兩端畫把手、浮出選單（停著時才畫）。
  var _handles = false;
  var _menu = false;

  /// 沒選到字時選單的位置（畫面座標）。
  Offset? _menuAt;
  var _scrolling = false;
  var _canPaste = false;

  /// 長按選到的詞（按著拖動時以它為準延伸）；拖把手時不動的那一端與手指離把手的差。
  ({TerminalSelectionPoint start, TerminalSelectionPoint end})? _word;
  var _pressing = false;
  TerminalSelectionPoint? _fixed;
  Offset _shift = Offset.zero;

  /// 拖到網格外面時一直捲動。
  Offset? _dragAt;
  Timer? _autoScroll;

  /// 把手或選單正在畫（點終端要先收起它們）。
  bool get active => _handles || _menu || _pressing;

  @override
  void initState() {
    super.initState();
    widget.selection.addListener(_selectionChanged);
  }

  @override
  void didUpdateWidget(TerminalTouchSelection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selection != widget.selection) {
      oldWidget.selection.removeListener(_selectionChanged);
      widget.selection.addListener(_selectionChanged);
    }
  }

  @override
  void dispose() {
    widget.selection.removeListener(_selectionChanged);
    _autoScroll?.cancel();
    if (_magnifier.shown) _magnifier.hide(removeFromOverlay: true);
    _magnifierInfo.dispose();
    super.dispose();
  }

  RenderBox? get _grid {
    final grid = widget.gridKey.currentContext?.findRenderObject();
    return grid is RenderBox && grid.attached && grid.hasSize ? grid : null;
  }

  /// 在建置、排版當中改不了狀態（輸入清掉選取、捲動通知）：等這一格畫完再改。
  void _rebuild() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  /// 選取被別處清掉（送出了輸入、緩衝換了）：把手與選單跟著收起。
  void _selectionChanged() {
    if (widget.selection.hasSelection || _pressing || _fixed != null || !_handles) return;
    _handles = false;
    if (_menuAt == null) _menu = false;
    if (!_menu) _hideOverlay();
    _rebuild();
  }

  void _hideOverlay() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_handles && !_menu) _overlay.hide();
      });
    } else {
      _overlay.hide();
    }
  }

  // ── 長按：選詞、按著拖動延伸 ──

  /// 長按（手指按著不動 550 毫秒）：選手指下的詞；按在空白處不選字，放開時在手指處出現選單。
  void press(Offset global) {
    _stopAutoScroll();
    _pressing = true;
    _menu = false;
    _handles = false;
    _menuAt = null;
    final point = widget.pointAt(global, cell: true);
    final word = point == null ? null : wordAt(widget.terminal, point.line, point.column);
    _word = word;
    if (word == null) {
      widget.selection.clear();
      _menuAt = global;
    } else {
      widget.selection.select(word.start, word.end);
      HapticFeedback.selectionClick();
      _showMagnifier(global, word.end);
    }
    _checkPaste();
    setState(() {});
  }

  /// 按著拖動：選取以詞為單位跟著手指延伸（往前拖時另一端是原本那個詞的尾端）。
  void pressMove(Offset global) {
    final word = _word;
    if (!_pressing) return;
    if (word == null) {
      _menuAt = global;
      return;
    }
    void extend(Offset at) {
      final cell = widget.pointAt(at, cell: true);
      final edge = widget.pointAt(at);
      if (cell == null || edge == null) return;
      final over = wordAt(widget.terminal, cell.line, cell.column);
      final TerminalSelectionPoint extent;
      if (_before(cell, word.start)) {
        extent = over?.start ?? edge;
        widget.selection.select(word.end, extent);
      } else {
        final end = over?.end ?? edge;
        extent = _before(end, word.end) ? word.end : end;
        widget.selection.select(word.start, extent);
      }
      _showMagnifier(at, extent);
    }

    extend(global);
    _autoScrollWhile(global, extend);
  }

  /// 放開：選到字時兩端出現把手；選單出現。
  void pressEnd() {
    if (!_pressing) return;
    _pressing = false;
    _stopAutoScroll();
    _hideMagnifier();
    _word = null;
    _handles = widget.selection.hasSelection;
    _showMenu();
  }

  /// 點了終端或外面：收起選取、把手與選單。原本有東西收起時傳回 true（這一下不再做別的，例如叫出鍵盤）。
  bool dismiss() {
    final shown = active || widget.selection.hasSelection;
    if (!shown) return false;
    _stopAutoScroll();
    _hideMagnifier();
    _pressing = false;
    _word = null;
    _fixed = null;
    _handles = false;
    _menu = false;
    _menuAt = null;
    widget.selection.clear();
    _hideOverlay();
    _rebuild();
    return true;
  }

  static bool _before(TerminalSelectionPoint a, TerminalSelectionPoint b) =>
      a.line.index < b.line.index || (a.line.index == b.line.index && a.column < b.column);

  // ── 選單 ──

  void _showMenu() {
    _menu = true;
    _overlay.show();
    _checkPaste();
    setState(() {});
  }

  /// 剪貼簿有沒有字（沒有時不列「粘贴」，跟系統的選單一樣）。長按一開始就問，放開時選單已經知道。只問有沒有、不讀內容，
  /// iOS 不會提示「粘贴自…」。網頁版問剪貼簿會跳出瀏覽器自己的「粘贴」提示：不問，一律列「粘贴」。
  void _checkPaste() {
    if (widget.onPaste == null) return;
    if (kIsWeb) {
      _canPaste = true;
      return;
    }
    Clipboard.hasStrings().then((has) {
      if (mounted && has != _canPaste) setState(() => _canPaste = has);
    });
  }

  List<ContextMenuButtonItem> _items() {
    final paste = widget.onPaste;
    final output = widget.onCopyOutput;
    return [
      if (widget.selection.hasSelection)
        ContextMenuButtonItem(
          type: ContextMenuButtonType.copy,
          onPressed: () {
            // 先拷貝（照現在的選取讀字），再收起。
            widget.onCopy();
            dismiss();
          },
        ),
      if (paste != null && _canPaste)
        ContextMenuButtonItem(
          type: ContextMenuButtonType.paste,
          onPressed: () {
            dismiss();
            paste();
          },
        ),
      if (output != null)
        ContextMenuButtonItem(
          label: '复制输出',
          onPressed: () {
            dismiss();
            output();
          },
        ),
    ];
  }

  /// 捲動時選單先收起，停下再出現（iOS 的做法）。
  bool _scrolled(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    final bool scrolling;
    if (notification is ScrollStartNotification) {
      scrolling = true;
    } else if (notification is ScrollEndNotification) {
      scrolling = false;
    } else {
      return false;
    }
    if (scrolling != _scrolling) {
      _scrolling = scrolling;
      if (_menu) _rebuild();
    }
    return false;
  }

  // ── 把手 ──

  /// 一端在網格裡的位置（網格自己的座標）：那一格的左緣、那一列的上下緣。
  Rect _caret(TerminalSelectionPoint point) {
    final cell = widget.cell;
    final top = point.line.index * cell.height - (widget.scroll.hasClients ? widget.scroll.offset : 0.0);
    return Rect.fromLTWH(point.column * cell.width, top, 2, cell.height);
  }

  void _handleStart(bool start, Offset global) {
    final range = widget.selection.range;
    final grid = _grid;
    if (range == null || grid == null) return;
    final moving = start ? range.start : range.end;
    _fixed = start ? range.end : range.start;
    _shift = grid.localToGlobal(_caret(moving).center) - global;
    setState(() {});
  }

  void _handleMove(Offset global) {
    final fixed = _fixed;
    if (fixed == null) return;
    void move(Offset at) {
      final point = widget.pointAt(at + _shift);
      if (point == null || point == fixed) return;
      widget.selection.select(fixed, point);
      _showMagnifier(at + _shift, point);
    }

    move(global);
    _autoScrollWhile(global, move);
  }

  void _handleEnd() {
    if (_fixed == null) return;
    _fixed = null;
    _stopAutoScroll();
    _hideMagnifier();
    _handles = widget.selection.hasSelection;
    _showMenu();
  }

  /// 選取兩端的把手（iOS 的樣子，跟程式碼編輯器同一種）：拖動時改那一端，另一端不動。
  Widget _handle(BuildContext context, TextSelectionHandleType type, Offset point, double lineHeight) {
    final controls = cupertinoTextSelectionHandleControls;
    final size = controls.getHandleSize(lineHeight);
    final anchor = controls.getHandleAnchor(type, lineHeight);
    final rect = Rect.fromLTWH(-anchor.dx, -anchor.dy, size.width, size.height);
    final hit = rect.expandToInclude(
      Rect.fromCircle(center: rect.center, radius: kMinInteractiveDimensionCupertino / 2),
    );
    final start = type == TextSelectionHandleType.left;
    return Positioned(
      left: point.dx + hit.left,
      top: point.dy + hit.top,
      width: hit.width,
      height: hit.height,
      child: TapRegion(
        groupId: _group,
        child: ExcludeSemantics(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            dragStartBehavior: DragStartBehavior.down,
            onPanStart: (details) => _handleStart(start, details.globalPosition),
            onPanUpdate: (details) => _handleMove(details.globalPosition),
            onPanEnd: (_) => _handleEnd(),
            onPanCancel: _handleEnd,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                rect.left - hit.left,
                rect.top - hit.top,
                hit.right - rect.right,
                hit.bottom - rect.bottom,
              ),
              child: controls.buildHandle(context, type, lineHeight),
            ),
          ),
        ),
      ),
    );
  }

  // ── 拖到網格外面時捲動 ──

  void _autoScrollWhile(Offset global, void Function(Offset global) extend) {
    _dragAt = global;
    _autoScroll ??= Timer.periodic(const Duration(milliseconds: 50), (_) {
      final grid = _grid;
      final at = _dragAt;
      if (!mounted || grid == null || at == null || !widget.scroll.hasClients) return;
      // 手機上網格常貼著鍵帽列與螢幕邊緣，手指很難拖到外面：離上下緣一列以內就開始捲。
      final local = grid.globalToLocal(at);
      final margin = widget.cell.height;
      final height = grid.size.height;
      final delta = local.dy < margin
          ? local.dy - margin
          : local.dy > height - margin
          ? local.dy - (height - margin)
          : 0.0;
      if (delta == 0) return;
      final position = widget.scroll.position;
      final target = (position.pixels + delta.clamp(-40.0, 40.0)).clamp(0.0, position.maxScrollExtent);
      if (target == position.pixels) return;
      widget.scroll.jumpTo(target);
      extend(at);
    });
  }

  void _stopAutoScroll() {
    _autoScroll?.cancel();
    _autoScroll = null;
    _dragAt = null;
  }

  // ── 放大鏡（iOS 原生版） ──

  bool get _magnifies => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  void _showMagnifier(Offset global, TerminalSelectionPoint point) {
    final grid = _grid;
    if (!_magnifies || grid == null) return;
    final transform = grid.getTransformTo(null);
    Rect toGlobal(Rect rect) => MatrixUtils.transformRect(transform, rect);
    final caret = _caret(point);
    _magnifierInfo.value = MagnifierInfo(
      globalGesturePosition: global,
      caretRect: toGlobal(caret),
      fieldBounds: toGlobal(Offset.zero & grid.size),
      currentLineBoundaries: toGlobal(Rect.fromLTWH(0, caret.top, grid.size.width, caret.height)),
    );
    if (!_magnifier.shown) {
      _magnifier.show(
        context: context,
        builder: (_) => CupertinoTextMagnifier(controller: _magnifier, magnifierInfo: _magnifierInfo),
      );
    }
  }

  void _hideMagnifier() {
    if (_magnifier.shown) _magnifier.hide();
  }

  // ── 浮層 ──

  Widget _overlayChild(BuildContext context, OverlayChildLayoutInfo info) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.selection, widget.scroll]),
      builder: (context, _) {
        final grid = _grid;
        final own = this.context.findRenderObject();
        if (grid == null || own is! RenderBox || !own.attached) return const SizedBox.shrink();
        // 網格的座標 → 浮層的座標（含鏡像縮放）。
        final transform = info.childPaintTransform.clone()..multiply(grid.getTransformTo(own));
        Offset map(Offset local) => MatrixUtils.transformPoint(transform, local);
        final visible = Offset.zero & grid.size;
        final range = widget.selection.range;
        final children = <Widget>[];
        if (_handles && range != null) {
          for (final type in [TextSelectionHandleType.left, TextSelectionHandleType.right]) {
            final caret = _caret(type == TextSelectionHandleType.left ? range.start : range.end);
            if (!visible.inflate(1).contains(caret.centerLeft)) continue;
            final bottom = map(caret.bottomLeft);
            children.add(_handle(context, type, bottom, (bottom - map(caret.topLeft)).distance));
          }
        }
        if (_menu && !_scrolling && !_pressing && _fixed == null) {
          Offset? above;
          Offset? below;
          final at = _menuAt;
          if (range != null) {
            final first = _caret(range.start);
            final last = _caret(range.end);
            // 選取捲出網格時不畫；跨列時置中在網格的寬度上，同一列時在兩端中間。
            if (last.bottom > 0 && first.top < visible.height) {
              final x = range.start.line.index == range.end.line.index
                  ? (first.left + last.left) / 2
                  : visible.width / 2;
              above = map(Offset(x, first.top.clamp(0.0, visible.height)));
              below = map(Offset(x, last.bottom.clamp(0.0, visible.height)));
            }
          } else if (at != null) {
            above = below = map(grid.globalToLocal(at));
          }
          final items = _items();
          if (above != null && below != null && items.isNotEmpty) {
            children.add(
              Positioned.fill(
                child: TapRegion(
                  groupId: _group,
                  child: CupertinoAdaptiveTextSelectionToolbar.buttonItems(
                    anchors: TextSelectionToolbarAnchors(primaryAnchor: above, secondaryAnchor: below),
                    buttonItems: items,
                  ),
                ),
              ),
            );
          }
        }
        if (children.isEmpty) return const SizedBox.shrink();
        return Stack(clipBehavior: Clip.none, children: children);
      },
    );
  }

  @override
  Widget build(BuildContext context) => TapRegion(
    groupId: _group,
    onTapOutside: (_) => dismiss(),
    child: NotificationListener<ScrollNotification>(
      onNotification: _scrolled,
      child: FloatPortal.layoutBuilder(controller: _overlay, overlayChildBuilder: _overlayChild, child: widget.child),
    ),
  );
}
