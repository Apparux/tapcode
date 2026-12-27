// 終端畫面（頂欄「对话／终端」切到終端時）：深色的原生終端嵌在介面裡。對應 web/src/Terminal.tsx 與 SessionView.tsx 的
// `.stage`、`.term-card`、回到最新、閱讀版的說明、「正在连接会话…」（styles.css 的「終端視窗」那一段）。
//
// - 畫的是會話的那一份終端（state/session_terminal.dart，跟 PTY 同大小）。PTY 的大小由正在看終端畫面的頁面一起決定：
//   這裡量出這台塞得下幾欄幾列交給會話畫面（[TerminalStage.onFit]，它回報給後端），後端取最寬的那一頁。照 PTY 原尺寸
//   排，略寬時縮到剛好的寬度；寬很多（電腦也在看）時改用依本機寬度重新換行的閱讀版（[TerminalStage.onReader]）。
// - 字、顏色照 xterm.js 的 DOM 繪製：設定的等寬字體（手機預設 Inconsolata、行高 1.1，其他字體行高 1；一格的寬高照
//   lib/theme/font_data.dart 的量法，連字關掉）、粗體 700、配色 --term-*、字對底色至少 4.5:1（淡色的字 2.25）、
//   粗體的前 8 色換亮色、淡色的字與底色半透明；框線與方塊自己畫（ui/box_glyphs.dart，網頁端 xterm.js 的 customGlyphs：
//   1 個 CSS 像素的實線、對齊裝置像素、格與格接得上），不調對比。游標照 xterm.js：終端拿到過焦點、按過鍵，或 CLI 切換過
//   全螢幕畫面之後才畫（state/session_terminal.dart 的 cursorShown）；有焦點時是一條線（直接鍵入一閃一閃），沒有焦點時
//   是空心的一格；CLI 藏起游標時不畫。
// - 捲回：手指上下拖照著走（放手照 iOS 的慣性與回彈；網頁端照行高一格一格跳，動態可以超越）。捲上去時右下角出現
//   「回到最新输出」，有新輸出時亮一個點。全螢幕畫面（alt screen）沒有捲回：CLI 開了滑鼠回報時，上下拖換成滾輪送給它。
// - 觸控：長按選字（iOS 的習慣：長按選詞、按著拖動延伸、放開後拖把手調整，選取上方浮出「复制」「粘贴」「复制输出」；
//   長按空白處只浮出「粘贴」「复制输出」，見 terminal_touch.dart）、雙指縮放終端字號（放開時才改）。「粘贴」把剪貼簿的字
//   照括號粘貼的規矩貼進終端（logic/keys.dart 的 pasteData），不進直接鍵入、不叫出鍵盤。只有直接鍵入時點終端才叫出鍵盤
//   （網頁端：觸控裝置只能用「直接键入」按鈕進入，避免鍵盤意外彈出），有選取時點終端只收起選取；滑鼠點終端就是直接鍵入。
// - 直接鍵入：鍵盤打的字（含中文輸入法選好的字）照原樣送進終端，退格送 DEL、送出鍵送回車；組字中的字畫在游標處。
//   用鍵盤的「粘贴」（或其他一次插入）換上好幾個字、又含換行時，跟上面的「粘贴」一樣照 pasteData 送（CLI 開啟括號粘貼
//   時包起來，殼層不會貼上就執行）；單獨的換行照舊送回車（logic/terminal_typing.dart 的 typedEdit）。
// - 右下角空著時淡淡畫 CLI 的吉祥物（`.terminal.has-room::after`）；閱讀版不畫。
//
// 桌面網格支援照字元格滑鼠拖選（含雙擊選詞、三擊選邏輯行）與自訂右鍵選單（複製、貼上、全選）；手機是上面的長按選字。終端裡的連結尚未接 WebLinksAddon。
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data' show Int32List;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show defaultTargetPlatform, listEquals;
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart' show AdaptiveTextSelectionToolbar, SelectionArea, SelectionAreaState;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:xterm/xterm.dart' show BufferLine, CellAttr, CellColor, MouseMode, MouseReportMode, Terminal;

import '../../cli/index.dart' show cliOf;
import '../../logic/ansi.dart';
import '../../logic/keys.dart' show pasteData;
import '../../logic/terminal_fit.dart';
import '../../logic/terminal_reader.dart';
import '../../logic/terminal_selection.dart';
import '../../logic/terminal_typing.dart';
import '../../platform/page.dart' show suppressBrowserContextMenu;
import '../../ui/context_menu.dart';
import '../../state/session_terminal.dart';
import '../../theme/theme.dart';
import '../../ui/box_glyphs.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/icon.dart';
import '../../ui/scroll_selection.dart';
import '../../ui/theme_part.dart';
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart';
import '../../ui/key_focus.dart';
import 'terminal_touch.dart';

/// 字號的範圍（網頁端 storage.ts 的 FONT_RANGE）。
const terminalFontRange = (min: 5, max: 22);

int clampTerminalFont(double size) => size.round().clamp(terminalFontRange.min, terminalFontRange.max);

/// 終端右下角浮水印的那一塊（樣式裡離右 18、底 16，寬 128、高 80）加上邊距：這麼大的右下角沒有字才畫。
const _corner = Size(150, 100);

/// 官方縮放辨識器也接受單指平移；終端只在雙指已按下時參與縮放競技，單指留給捲動。
class _TerminalScaleRecognizer extends ScaleGestureRecognizer {
  _TerminalScaleRecognizer() : super(supportedDevices: const {PointerDeviceKind.touch});

  @override
  void resolve(GestureDisposition disposition) {
    if (disposition == GestureDisposition.accepted && pointerCount < 2) return;
    super.resolve(disposition);
  }
}

class TerminalStage extends StatefulWidget {
  const TerminalStage({
    super.key,
    required this.terminal,
    required this.size,
    required this.fontSize,
    required this.agent,
    required this.mine,
    required this.direct,
    required this.connecting,
    required this.focusNode,
    required this.onFit,
    required this.onReader,
    required this.onInput,
    this.onCopyOutput,
    this.onPinch,
    this.onDirect,
    this.hasOlder = false,
    this.loadingOlder = false,
    this.onLoadOlder,
    this.peek = false,
    this.shell = false,
  });

  final SessionTerminal terminal;

  /// PTY 的大小（後端的 size）；還沒收到時照會話那一份終端現在的大小。
  final ({int cols, int rows})? size;

  /// 終端字號（偏好，網頁端的 prefs.fontSize：觸控 12、滑鼠 13）。
  final int fontSize;

  /// 會話的 CLI：浮水印畫它的吉祥物。
  final String agent;

  /// 這台握著輸入權、能輸入（CLI 在跑、連著）。
  final bool mine;

  /// 直接鍵入：鍵盤打的字直接送進終端。
  final bool direct;

  /// 正在連上會話串流（第一次）。
  final bool connecting;

  /// 終端的焦點：直接鍵入時在它身上，鍵盤打的字送進終端。
  final FocusNode focusNode;

  /// 這台的終端區塊塞得下幾欄幾列（字號、大小變了就再報）。
  final void Function(int cols, int rows) onFit;

  /// 改用閱讀版、換回終端時通知。
  final ValueChanged<bool> onReader;

  /// 要送進終端的字（直接鍵入打的字、實體鍵盤的按鍵、滾輪）；[typed] 是鍵盤打的字（黏滯的 Ctrl、Alt 只套用在這種）。
  final void Function(String data, {bool typed}) onInput;

  /// 觸控長按浮出的選單裡的「复制输出」：打開複製整份輸出的那一頁（附屬終端沒有）。
  final VoidCallback? onCopyOutput;

  /// 雙指縮放結束：新的字號。
  final ValueChanged<int>? onPinch;

  /// 滑鼠點了終端：進入直接鍵入。
  final VoidCallback? onDirect;

  /// 執行內核仍有比目前視窗更早的終端輸出可供按需載入。
  final bool hasOlder;

  /// 正在按需載入更早的完整終端歷史。
  final bool loadingOlder;

  /// 使用者捲到頂端附近點按「加载更早终端记录」時觸發。
  final VoidCallback? onLoadOlder;

  /// 只在對話下半部露出（讀不到 CLI 的選單，網頁端 `.stage.is-peek`）：「正在连接会话…」、閱讀版的說明、回到最新输出
  /// 這幾個浮在終端上的都不放（網頁端只在終端畫面放）。
  final bool peek;

  /// 右側欄與對話下面的附屬終端（shells_panel.dart，網頁端 `.shell-card`）：不留 `.stage` 的四周（外面的 `.shell-view`
  /// 留），卡片的內距 6 2 4 8、圓角 10，有焦點時外圈亮品牌色 26%（主終端 30%）。
  final bool shell;

  @override
  State<TerminalStage> createState() => TerminalStageState();
}

class TerminalStageState extends State<TerminalStage> {
  final _scroll = ScrollController();
  final _gridKey = GlobalKey();
  final _selection = TerminalSelection();
  Object? _selectionBuffer;
  int? _selectionColumns;
  final _selectionFocus = FocusNode(debugLabel: '终端选字', skipTraversal: true);
  Offset? _selectionAt;
  Timer? _selectionScroll;
  int? _mousePointer;
  Offset? _mouseDownGlobal;
  var _mouseDragging = false;
  var _mouseTapCount = 0;
  Duration? _lastMouseTapAt;
  Offset? _lastMouseTapPos;
  TerminalCellHit? _mouseAnchorHit;
  TerminalSelectionRange? _mouseWordAnchor;
  TerminalSelectionRange? _mouseLineAnchor;
  var _gridMouseHandledTap = false;
  var _ownMenuOpen = false;
  void Function()? _stopContextMenuGuard;
  final _readerKey = GlobalKey<_ReaderViewState>();
  final _touchKey = GlobalKey<TerminalTouchSelectionState>();
  double? _modeFraction;
  Timer? _modeSettle;

  /// 捲上去了（不在最新的地方）、靠近頂端、捲上去之後有新輸出。
  var _away = false;
  var _nearTop = false;
  var _unread = false;
  bool? _tickersEnabled;

  /// 閱讀版開著；上一次回報的塞得下的欄列數，以及僅高度變化時的防抖狀態。
  var _reader = false;
  int? _reportedCols;
  int? _reportedRows;
  Timer? _fitTimer;
  ({int cols, int rows})? _pendingFit;
  int? _fitCols;
  Timer? _widthSettle;
  bool get _widthChanging => _widthSettle?.isActive ?? false;

  /// 雙指縮放中的字號（放開才改）。
  int? _pinchSize;
  double? _pinchStart;

  /// 「已复制」這類閃一下的提示（跟縮放的字號同一個標籤，放在右上角）。
  String? _flash;
  Timer? _flashTimer;

  /// 非直接鍵入態輕點終端時的引導提示（3 秒自動收起，點按直接開啟直接鍵入）。
  var _directHint = false;
  Timer? _directHintTimer;

  /// 右下角空著（畫浮水印）；量的計時器（最多每 300 毫秒一次）。
  var _room = false;
  Timer? _roomTimer;

  /// 組字中的字（中文輸入法的拼音），畫在游標處。
  String? _composing;

  /// 游標一閃一閃（直接鍵入、有焦點時）：亮著嗎。
  var _blinkOn = true;
  Timer? _blink;

  /// 最近一次排版量到的一格大小、縮放比與閱讀版的裁切欄數。
  CellSize? _cell;
  double _scale = 1;

  @override
  void initState() {
    super.initState();
    widget.terminal.addListener(_changed);
    widget.focusNode.addListener(_focusChanged);
    _stopContextMenuGuard = suppressBrowserContextMenu(_shouldSuppressBrowserContextMenu);
    _syncBlink();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    if (_tickersEnabled == true && !enabled) {
      clearCachedParagraphs();
    }
    if (_tickersEnabled != enabled) {
      _tickersEnabled = enabled;
      _syncBlink();
    }
  }

  @override
  void didUpdateWidget(TerminalStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.terminal != widget.terminal) {
      oldWidget.terminal.removeListener(_changed);
      widget.terminal.addListener(_changed);
      _selection.clear();
    }
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode.removeListener(_focusChanged);
      widget.focusNode.addListener(_focusChanged);
    }
    if (oldWidget.direct != widget.direct || oldWidget.mine != widget.mine) {
      _syncBlink();
      if (widget.direct || !widget.mine) _clearDirectHint();
    }
  }

  @override
  void dispose() {
    _ownMenuOpen = false;
    _stopContextMenuGuard?.call();
    widget.terminal.removeListener(_changed);
    widget.focusNode.removeListener(_focusChanged);
    _widthSettle?.cancel();
    _fitTimer?.cancel();
    _modeSettle?.cancel();
    _selectionScroll?.cancel();
    _selection.dispose();
    _selectionFocus.dispose();
    _scroll.dispose();
    _flashTimer?.cancel();
    _directHintTimer?.cancel();
    _roomTimer?.cancel();
    _blink?.cancel();
    super.dispose();
  }

  /// 目前終端選取的純文字（測試與複製共用）。
  String get selectedText =>
      _reader ? (_readerKey.currentState?.selectedText ?? '') : _selection.text(widget.terminal.terminal);

  /// 目前是否有有效選取範圍。
  bool get hasSelection => _reader ? (_readerKey.currentState?.hasSelection ?? false) : _selection.hasSelection;

  /// 目前終端網格快取的原生段落數量（供記憶體診斷與背景釋放驗證）。
  int get cachedParagraphCount {
    final grid = _gridKey.currentContext?.findRenderObject();
    return grid is _RenderTerminalGrid ? grid.cachedParagraphCount : 0;
  }

  /// 釋放終端網格快取的原生 `ui.Paragraph`（分頁退入背景時回收 C++ 排版記憶體）。
  void clearCachedParagraphs() {
    final grid = _gridKey.currentContext?.findRenderObject();
    if (grid is _RenderTerminalGrid) {
      grid._clearParagraphs();
      grid._looks.clear();
    }
  }

  /// 測試用：目前終端網格快取的已編譯列數。
  @visibleForTesting
  int get debugCompiledRowCount {
    final grid = _gridKey.currentContext?.findRenderObject();
    return grid is _RenderTerminalGrid ? grid.cachedRowCount : 0;
  }

  /// 測試用：目前閱讀版快取的已轉換列元件數。
  @visibleForTesting
  int get debugReaderCachedLineCount => _readerKey.currentState?.debugCachedLineCount ?? 0;

  /// 測試用：檢查瀏覽器 `contextmenu` 事件落在根視窗邏輯座標 [viewPosition] 時是否會被此終端攔截。
  @visibleForTesting
  bool debugShouldSuppressContextMenu(Offset viewPosition) =>
      _shouldSuppressBrowserContextMenu(viewPosition.dx, viewPosition.dy);

  /// 測試用：目前網格在根視窗邏輯座標系下繪製的各列選取反白矩形。
  @visibleForTesting
  List<Rect> debugSelectionRects() {
    final grid = _gridKey.currentContext?.findRenderObject();
    if (grid is! _RenderTerminalGrid || !grid.attached) return const [];
    return grid.debugSelectionRectsInGlobal();
  }

  bool _shouldSuppressBrowserContextMenu(double clientX, double clientY) {
    if (!mounted) return false;
    if (_ownMenuOpen) return true;
    if (!TickerMode.valuesOf(context).enabled) return false;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    final view = View.maybeOf(context);
    if (view == null) return false;
    final position = Offset(clientX, clientY);
    if (!(Offset.zero & box.size).contains(box.globalToLocal(position))) return false;
    final hit = HitTestResult();
    WidgetsBinding.instance.hitTestInView(hit, position, view.viewId);
    return hit.path.any((entry) => identical(entry.target, box));
  }

  void _changed() {
    final term = widget.terminal.terminal;
    if (_selectionBuffer != null &&
        (!identical(_selectionBuffer, term.buffer) || _selectionColumns != term.viewWidth)) {
      _selection.clear();
    }
    _selectionBuffer = term.buffer;
    _selectionColumns = term.viewWidth;
    if (_away && !_unread) setState(() => _unread = true);
    if (_wheel != _wheeling) setState(() => _wheeling = _wheel);
    _scheduleRoom();
  }

  void _focusChanged() {
    _syncBlink();
    if (mounted) setState(() {});
  }

  bool get _focused => widget.direct && widget.mine && widget.focusNode.hasFocus;

  /// 游標閃爍（xterm.js 的 cursorBlink：直接鍵入、這台握著輸入權時；一秒一次，亮半秒）。
  void _syncBlink() {
    final on = _focused && (_tickersEnabled ?? true);
    if (on && _blink == null) {
      _blinkOn = true;
      _blink = Timer.periodic(const Duration(milliseconds: 500), (_) {
        if (mounted) setState(() => _blinkOn = !_blinkOn);
      });
    } else if (!on && _blink != null) {
      _blink!.cancel();
      _blink = null;
      _blinkOn = true;
    }
  }

  /// 捲到最新的地方（送出之後、切到終端時）。
  void bottom() {
    final reading = _readerKey.currentState?._scroll;
    if (_reader && reading != null && reading.hasClients) reading.jumpTo(reading.position.maxScrollExtent);
    if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    if (_away || _unread || _nearTop) setState(() => _away = _unread = _nearTop = false);
  }

  /// 閃一下的提示（「已复制」或剪貼簿權限提示），時間到自動收起。
  void flash(String text, {Duration duration = const Duration(seconds: 1)}) {
    setState(() => _flash = text);
    _flashTimer?.cancel();
    _flashTimer = Timer(duration, () {
      if (mounted) setState(() => _flash = null);
    });
  }

  void _showDirectHint() {
    _directHintTimer?.cancel();
    if (!_directHint) setState(() => _directHint = true);
    _directHintTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _directHint) setState(() => _directHint = false);
    });
  }

  void _clearDirectHint() {
    _directHintTimer?.cancel();
    _directHintTimer = null;
    if (_directHint) setState(() => _directHint = false);
  }

  void _scrolled(ScrollMetrics metrics) {
    final cellHeight = _cell?.height ?? 13;
    final away = metrics.maxScrollExtent - metrics.pixels >= cellHeight * 0.5;
    final nearTop = away && metrics.pixels <= cellHeight * 3;
    if (away != _away || nearTop != _nearTop) {
      setState(() {
        _away = away;
        _nearTop = nearTop;
      });
    }
    if (!away && _unread) setState(() => _unread = false);
    _scheduleRoom();
  }

  void _scheduleRoom() => _roomTimer ??= Timer(const Duration(milliseconds: 300), _checkRoom);

  /// 右下角那一塊（照畫出來的格子大小換算）沒有字才畫浮水印。
  void _checkRoom() {
    _roomTimer = null;
    final cell = _cell;
    if (!mounted || cell == null) return;
    final term = widget.terminal.terminal;
    final lines = term.buffer.lines;
    final rows = math.min(term.viewHeight, (_corner.height / (cell.height * _scale)).ceil());
    final cols = math.min(term.viewWidth, (_corner.width / (cell.width * _scale)).ceil());
    final top = _scroll.hasClients ? (_scroll.position.pixels / cell.height).round() : term.buffer.scrollBack;
    var empty = true;
    for (var y = term.viewHeight - rows; y < term.viewHeight && empty; y++) {
      final index = top + y;
      if (index < 0 || index >= lines.length) continue;
      final text = lineText(lines[index]);
      final start = term.viewWidth - cols;
      if (text.runes.length > start && text.runes.skip(start).any((code) => code != 0x20)) empty = false;
    }
    if (empty != _room) setState(() => _room = empty);
  }

  /// 塞得下的欄列數變了才報（太小的不報：還沒排好、或藏起來的會話）。
  /// 首次回報或欄數變更立即送出；僅列數變動時（例如手機鍵盤升降動畫）待高度穩定後一次回報，
  /// 避免動畫期間連續觸發 PTY SIGWINCH 導致 CLI 反覆清屏跳回第一行。
  void _report(int cols, int rows) {
    if (!reportableFit(cols, rows)) return;
    if (cols == _reportedCols && rows == _reportedRows) {
      _fitTimer?.cancel();
      _fitTimer = null;
      _pendingFit = null;
      return;
    }
    if (_reportedCols == null || cols != _reportedCols) {
      _fitTimer?.cancel();
      _fitTimer = null;
      _pendingFit = null;
      _reportedCols = cols;
      _reportedRows = rows;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onFit(cols, rows);
      });
      return;
    }
    final pending = _pendingFit;
    if (pending != null && pending.cols == cols && pending.rows == rows && (_fitTimer?.isActive ?? false)) return;
    _pendingFit = (cols: cols, rows: rows);
    _fitTimer?.cancel();
    _fitTimer = Timer(const Duration(milliseconds: 220), () {
      _fitTimer = null;
      final next = _pendingFit;
      _pendingFit = null;
      if (!mounted || next == null) return;
      if (next.cols == _reportedCols && next.rows == _reportedRows) return;
      _reportedCols = next.cols;
      _reportedRows = next.rows;
      widget.onFit(next.cols, next.rows);
    });
  }

  void _setReader(bool reader) {
    if (reader == _reader) return;
    final current = _reader ? _readerKey.currentState?._scroll : _scroll;
    if (current != null && current.hasClients) {
      final position = current.position;
      _modeFraction = position.maxScrollExtent > 0 ? (position.pixels / position.maxScrollExtent).clamp(0.0, 1.0) : 1;
    }
    _reader = reader;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onReader(reader);
    });
  }

  // ── 雙指縮放：只改終端字號（結束時才改），不放大整頁。 ──

  void _pinchStartAt(ScaleStartDetails details) {
    if (details.pointerCount < 2) return;
    _pinchStart = widget.fontSize.toDouble();
  }

  void _pinchUpdate(ScaleUpdateDetails details) {
    final start = _pinchStart;
    if (start == null || details.pointerCount < 2) return;
    final next = clampTerminalFont(start * details.scale);
    if (next != _pinchSize) setState(() => _pinchSize = next);
  }

  void _pinchEnd(ScaleEndDetails details) {
    final next = _pinchSize;
    _pinchStart = null;
    if (next == null) return;
    setState(() => _pinchSize = null);
    if (next != widget.fontSize) widget.onPinch?.call(next);
  }

  // ── 全螢幕畫面開了滑鼠回報：手指上下拖換成滾輪（每移動約 1.8 行高送一次，以行為單位）。 ──

  double _wheelFrom = 0;

  /// 上一次建手勢時是不是換成滾輪（全螢幕畫面開了滑鼠回報）。
  var _wheeling = false;

  bool get _wheel {
    final term = widget.terminal.terminal;
    return term.isUsingAltBuffer && term.mouseMode != MouseMode.none && widget.mine;
  }

  void _wheelStart(DragStartDetails details) => _wheelFrom = details.localPosition.dy;

  void _wheelUpdate(DragUpdateDetails details, Offset at) {
    final step = math.max(16.0, widget.fontSize * 2.2);
    final dy = details.localPosition.dy - _wheelFrom;
    if (dy.abs() < step) return;
    _wheelFrom = details.localPosition.dy;
    _sendWheel(at, up: dy > 0);
  }

  void _pointerWheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || event.scrollDelta.dy == 0 || !_wheel) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      _sendWheel(event.localPosition, up: event.scrollDelta.dy < 0);
    });
  }

  void _sendWheel(Offset at, {required bool up}) {
    final cell = _cell;
    if (cell == null || !_wheel) return;
    final term = widget.terminal.terminal;
    final col = (at.dx / (cell.width * _scale)).floor().clamp(0, term.viewWidth - 1) + 1;
    final row = (at.dy / (cell.height * _scale)).floor().clamp(0, term.viewHeight - 1) + 1;
    final button = up ? 64 : 65;
    widget.onInput(
      term.mouseReportMode == MouseReportMode.sgr
          ? '\x1b[<$button;$col;${row}M'
          : '\x1b[M${String.fromCharCodes([32 + button, 32 + math.min(col, 223), 32 + math.min(row, 223)])}',
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final mobile = UiScale.mobileOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final palette = TerminalPalette.of(c);
    final focused = _focused;
    // `.stage`：手機 6 6 0、電腦 12 16 0；`.term-card`：手機內距 6 2 2 8、圓角 10，電腦 10 4 6 14、圓角 12。附屬終端見 [shell]。
    final shell = widget.shell;
    final radius = shell
        ? TapSizes.radiusMd * px
        : mobile
        ? TapSizes.radiusMd
        : TapSizes.radiusLg;
    final card = Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: c.termBg,
        border: Border.all(color: c.termBorder, width: px),
        borderRadius: BorderRadius.circular(radius),
      ),
      padding: shell
          ? EdgeInsets.fromLTRB(8 * px, 6 * px, 2 * px, 4 * px)
          : mobile
          ? const EdgeInsets.fromLTRB(8, 6, 2, 2)
          : EdgeInsets.fromLTRB(14 * px, 10 * px, 4 * px, 6 * px),
      child: LayoutBuilder(builder: (context, box) => _body(context, box, palette, touch, px)),
    );
    final showReaderNote = _reader && widget.size != null && !widget.peek && !widget.shell;
    final showDirectHint =
        _directHint && !widget.direct && widget.mine && !widget.peek && !widget.shell && widget.onDirect != null;
    final showLoadOlder =
        widget.hasOlder && widget.onLoadOlder != null && _away && _nearTop && !widget.peek && !widget.shell;
    // 浮在終端上的（照 `.stage` 擺，含它的內距）：「正在连接会话…」置中、閱讀版的說明在上方、回到最新输出在右下角
    // （手機離右 16、底 10，電腦 26、12）。
    return Stack(
      // 附屬終端的卡片撐滿這一層，焦點的外圈畫在外面，不能裁掉。
      clipBehavior: shell ? Clip.none : Clip.hardEdge,
      children: [
        Padding(
          padding: shell
              ? EdgeInsets.zero
              : mobile
              ? const EdgeInsets.fromLTRB(6, 6, 6, 0)
              : EdgeInsets.fromLTRB(16 * px, 12 * px, 16 * px, 0),
          // 直接鍵入、焦點在終端裡時外框亮起來（`.stage.is-direct .term-card:focus-within`、`.shell-card:focus-within`）。
          child: AnimatedContainer(
            duration: TapMotion.normal,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(radius),
              boxShadow: [
                if (focused)
                  BoxShadow(
                    color: c.brand.withValues(alpha: shell ? 0.26 : 0.3),
                    spreadRadius: 3 * px,
                  ),
              ],
            ),
            child: card,
          ),
        ),
        // 附屬終端（`shell`）沒有這兩條：網頁端 ShellsPanel.tsx 只在斷線時寫「正在重新连接…」（shells_panel.dart 的
        // `_ShellHint`），沒有「正在连接会话…」與閱讀版的說明。
        if (widget.connecting && !widget.peek && !widget.shell)
          Positioned.fill(
            child: IgnorePointer(
              child: Semantics(
                liveRegion: true,
                child: Center(
                  child: Text('正在连接会话…', style: TapText.sans(12.0714, color: mix(c.termFg, 0.55, c.termBg))),
                ),
              ),
            ),
          ),
        if (showReaderNote)
          Positioned(
            top: 18 * px,
            left: 16 * px,
            right: 16 * px,
            child: Center(child: _ReaderNote(cols: widget.size!.cols)),
          ),
        if (showDirectHint)
          Positioned(
            top: (showReaderNote ? 46 : 16) * px,
            left: 16 * px,
            right: 16 * px,
            child: Center(
              child: _DirectHintPill(
                onTap: () {
                  _clearDirectHint();
                  widget.onDirect?.call();
                  widget.focusNode.requestFocus();
                },
              ),
            ),
          ),
        if (showLoadOlder)
          Positioned(
            top: ((showReaderNote ? 46 : 16) + (showDirectHint ? 38 : 0)) * px,
            left: 16 * px,
            right: 16 * px,
            child: Center(
              child: _LoadOlderPill(loading: widget.loadingOlder, onTap: widget.onLoadOlder!),
            ),
          ),
        Positioned(
          right: (mobile ? 16 : 26) * px,
          bottom: (mobile ? 10 : 12) * px,
          child: _JumpButton(shown: _away && !widget.peek, unread: _unread, onTap: bottom),
        ),
      ],
    );
  }

  Widget _body(BuildContext context, BoxConstraints box, TerminalPalette palette, bool touch, double px) {
    final dpr = MediaQuery.devicePixelRatioOf(context) * px;
    // 設定的等寬字體（字型載好之後才換過來；不看主題的 --mono，網頁端的 xterm 也直接用設定的字體）：一格的寬高照它的量法，
    // 行高照 fonts.ts（Inconsolata 1.1，其他 1）。
    final face = TapFonts.of(context).terminal;
    final metrics = monoMetricsOf(face);
    final css = cellSizeOf(widget.fontSize.toDouble(), face.lineHeight, dpr, metrics: metrics);
    final cell = (width: css.width * px, height: css.height * px);
    final fontSize = widget.fontSize * px;
    // 照 CSS 像素算塞得下幾欄（捲軸那一條的寬也照 CSS 像素）。
    final fit = fitOf(box.maxWidth / px, box.maxHeight / px, css, touch: touch);
    _report(fit.cols, fit.rows);
    final size = widget.size;
    // 寬度先變、遠端 PTY 稍後回報時先保留顯示模式，避免旋轉或改字號途中反覆重建閱讀版。
    if (_fitCols != null && _fitCols != fit.cols) {
      _widthSettle?.cancel();
      _widthSettle = Timer(const Duration(milliseconds: 200), () {
        if (mounted) setState(() {});
      });
    }
    _fitCols = fit.cols;
    var reader = _widthChanging ? _reader : size != null && readerFor(size.cols, fit.cols);
    final currentScroll = _reader ? _readerKey.currentState?._scroll : _scroll;
    if (reader != _reader &&
        currentScroll != null &&
        currentScroll.hasClients &&
        currentScroll.position.isScrollingNotifier.value) {
      // 遠端桌面離開後才縮回手機寬度時，先讓正在進行的拖動結束，再交接顯示模式。
      reader = _reader;
      _modeSettle ??= Timer(const Duration(milliseconds: 80), () {
        _modeSettle = null;
        if (mounted) setState(() {});
      });
    }
    _setReader(reader);
    final cols = size?.cols ?? widget.terminal.cols;
    final scale = _widthChanging ? _scale : mirrorScale(box.maxWidth / px, cols, css, touch: touch, reader: reader);
    final wheeling = _wheel;
    if (cell != _cell || scale != _scale) {
      _cell = cell;
      _scale = scale;
      _scheduleRoom();
    }
    final mascot = Mascot.named(cliOf(widget.agent)?.mascot);
    final Widget content;
    if (reader) {
      content = _ReaderView(
        key: _readerKey,
        initialFraction: _modeFraction,
        onScroll: _scrolled,
        terminal: widget.terminal,
        palette: palette,
        fontSize: fontSize,
        clip: readerClip(fit.cols),
        onMouseDown: _readerDown,
        onMouseUp: _readerUp,
        onPaste: touch && widget.mine ? () => unawaited(_paste()) : null,
        onCopyOutput: touch ? widget.onCopyOutput : null,
      );
    } else {
      Widget grid = _GridView(
        gridKey: _gridKey,
        selection: _selection,
        selectionColor: TapTheme.colorsOf(context).selectionBg,
        clampSelectionToContent: !touch,
        terminal: widget.terminal,
        controller: _scroll,
        cell: cell,
        fontSize: fontSize,
        face: face,
        metrics: metrics,
        palette: palette,
        // 一個邏輯像素幾個裝置像素（列的上緣、框線對齊用）：縮到剛好的寬度時連縮放一起算。
        dpr: dpr / px * scale,
        cursor: _focused ? (_blinkOn ? _Cursor.bar : _Cursor.off) : _Cursor.outline,
        composing: _composing,
        scrollable: !wheeling,
        onScroll: _scrolled,
        initialFraction: _modeFraction,
      );
      if (!touch) {
        grid = Focus(
          focusNode: _selectionFocus,
          onKeyEvent: _selectionKey,
          child: MouseRegion(
            cursor: SystemMouseCursors.text,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: _mouseDown,
              onPointerMove: _mouseMove,
              onPointerUp: _mouseUp,
              onPointerCancel: _mouseCancel,
              child: grid,
            ),
          ),
        );
      } else {
        // 觸控的長按選字、把手與選單（terminal_touch.dart）；長按由下面的手勢交過去。
        grid = TerminalTouchSelection(
          key: _touchKey,
          selection: _selection,
          terminal: widget.terminal.terminal,
          scroll: _scroll,
          gridKey: _gridKey,
          cell: cell,
          pointAt: _selectionPoint,
          onCopy: () => unawaited(_copySelection(flashDone: true)),
          onPaste: widget.mine ? () => unawaited(_paste()) : null,
          onCopyOutput: widget.onCopyOutput,
          child: grid,
        );
      }
      // 縮放比跨過 1 時保持同一個網格與捲動活動，不能切換容器後把歷史位置重設成停底。
      content = Listener(
        onPointerSignal: wheeling ? _pointerWheel : null,
        child: OverflowBox(
          alignment: Alignment.topLeft,
          minWidth: box.maxWidth / scale,
          maxWidth: box.maxWidth / scale,
          minHeight: box.maxHeight / scale,
          maxHeight: box.maxHeight / scale,
          child: Transform.scale(
            scale: scale,
            alignment: Alignment.topLeft,
            child: _TerminalScrollbar(controller: _scroll, enabled: !wheeling, child: grid),
          ),
        ),
      );
    }
    _modeFraction = null;
    final badge = _pinchSize != null ? '${_pinchSize}px' : _flash;
    // 「原生 CLI 会话输出」（網頁端 `.terminal` 的名稱）裡面是直接鍵入時的輸入框「原生终端输入」（子節點在上面，點得到）。
    // 手勢不進語意樹（長按、縮放、拖動會變成捲動之類的動作，網頁版的語意層把它當成捲動區，點擊穿過去）。
    return Semantics(
      container: true,
      label: '原生 CLI 会话输出',
      child: RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        gestures: {
          // 觸控長按選字（terminal_touch.dart）。閱讀版的字由它自己的選字那一層選（網頁端 `.term-reader` 的 user-select: text）。
          if (touch && !reader)
            LongPressGestureRecognizer: GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(
                duration: const Duration(milliseconds: 550),
                supportedDevices: const {PointerDeviceKind.touch},
              ),
              (recognizer) => recognizer
                ..onLongPressStart = ((details) => _touchKey.currentState?.press(details.globalPosition))
                ..onLongPressMoveUpdate = ((details) => _touchKey.currentState?.pressMove(details.globalPosition))
                ..onLongPressEnd = ((_) => _touchKey.currentState?.pressEnd()),
            ),
          if (touch && widget.onPinch != null)
            _TerminalScaleRecognizer: GestureRecognizerFactoryWithHandlers<_TerminalScaleRecognizer>(
              _TerminalScaleRecognizer.new,
              (recognizer) => recognizer
                ..onStart = _pinchStartAt
                ..onUpdate = _pinchUpdate
                ..onEnd = _pinchEnd,
            ),
          TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
            TapGestureRecognizer.new,
            (recognizer) => recognizer.onTapUp = (details) {
              if (details.kind == PointerDeviceKind.mouse) {
                if (_gridMouseHandledTap || reader) return;
                _selection.clear();
                if (widget.mine && (widget.direct || widget.onDirect != null)) {
                  widget.onDirect?.call();
                  widget.focusNode.requestFocus();
                }
              } else if (_touchKey.currentState?.dismiss() ?? false) {
                // 有選取或選單時點終端：只收起它們（iOS 的做法），不叫出鍵盤。
              } else if (widget.direct && widget.mine) {
                // 直接鍵入時點終端：叫回收起的鍵盤。
                _TerminalInput.show(widget.focusNode);
              } else if (!widget.direct && widget.mine && !widget.peek && !widget.shell && widget.onDirect != null) {
                // 非直接鍵入態輕點終端：浮出可點提示引導開啟直接鍵入，不強行彈出鍵盤。
                _showDirectHint();
              }
            },
          ),
          // 全螢幕畫面開了滑鼠回報時，手指與觸控板上下捲動換成滾輪；滑鼠由實體滾輪送出，左鍵拖動留給字元格選字。
          if (wheeling && !reader)
            VerticalDragGestureRecognizer: GestureRecognizerFactoryWithHandlers<VerticalDragGestureRecognizer>(
              () => VerticalDragGestureRecognizer(
                supportedDevices: const {
                  PointerDeviceKind.touch,
                  PointerDeviceKind.stylus,
                  PointerDeviceKind.invertedStylus,
                  PointerDeviceKind.trackpad,
                },
              ),
              (recognizer) => recognizer
                ..onStart = _wheelStart
                ..onUpdate = (details) => _wheelUpdate(details, details.localPosition),
            ),
        },
        child: _TerminalInput(
          focusNode: widget.focusNode,
          enabled: widget.direct && widget.mine,
          terminal: widget.terminal,
          onInput: (data, {typed = false}) {
            _selection.clear();
            widget.onInput(data, typed: typed);
          },
          reader: reader,
          onCopySelection: () => _copySelection(flashDone: true),
          onPaste: () => _paste(direct: true),
          hasSelection: () => _selection.hasSelection,
          onComposing: (text) {
            if (text != _composing) setState(() => _composing = text);
          },
          caret: () {
            final cursor = _cursorRect(cell, scale);
            final box = context.findRenderObject() as RenderBox?;
            if (cursor == null || box == null || !box.attached || !box.hasSize) return null;
            return (transform: box.getTransformTo(null), rect: cursor, size: box.size);
          },
          child: Stack(
            children: [
              // 終端的內容不進語意樹（網頁端的閱讀版是 aria-hidden，xterm 也沒開讀屏模式）：捲動區在網頁版的語意層會變成
              // 真的捲動元素，蓋住上面的輸入框。
              Positioned.fill(child: ExcludeSemantics(child: content)),
              // 浮水印（`.terminal.has-room::after`）：右下角空著時淡淡畫 CLI 的吉祥物，點得穿；閱讀版不畫。
              if (_room && !reader && ViewPrefs.mascotsOf(context))
                Positioned(
                  right: 18 * px,
                  bottom: 16 * px,
                  child: IgnorePointer(
                    child: ExcludeSemantics(
                      child: Opacity(
                        opacity: 0.12,
                        child: MascotView(mascot, width: 128 * px, height: 80 * px, fit: BoxFit.contain),
                      ),
                    ),
                  ),
                ),
              if (badge != null)
                Positioned(
                  top: 10 * px,
                  left: _pinchSize != null ? 0 : 12 * px,
                  right: _pinchSize != null ? 0 : 12 * px,
                  child: Align(
                    alignment: _pinchSize != null ? Alignment.topCenter : Alignment.topRight,
                    child: _Badge(text: badge),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 畫面上一點落在哪一列、哪一欄（觸控長按選詞與把手調整用）：[cell] 為真時是手指下那一格，否則是最近的格線。
  TerminalSelectionPoint? _selectionPoint(Offset global, {bool cell = false}) {
    final grid = _gridKey.currentContext?.findRenderObject();
    final size = _cell;
    final lines = widget.terminal.terminal.buffer.lines;
    if (grid is! RenderBox || size == null || lines.length == 0) return null;
    // globalToLocal 同時消化 UiScale 與鏡像縮放，不用以視窗座標反推格子。
    final local = grid.globalToLocal(global);
    final scroll = _scroll.hasClients ? _scroll.offset : 0.0;
    final y = ((local.dy + scroll) / size.height).floor().clamp(0, lines.length - 1);
    final column = local.dx / size.width;
    final x = cell ? column.floor().clamp(0, widget.terminal.cols - 1) : column.round().clamp(0, widget.terminal.cols);
    return (line: lines[y], column: x);
  }

  /// 桌面滑鼠座標換算為游標所在的字元格（含中文寬字與行尾空白）。
  TerminalCellHit? _hitCell(Offset global, {int? anchorLineIndex}) {
    final grid = _gridKey.currentContext?.findRenderObject();
    final size = _cell;
    final buffer = widget.terminal.terminal.buffer;
    if (grid is! RenderBox || size == null || buffer.lines.length == 0) return null;
    final local = grid.globalToLocal(global);
    final scroll = _scroll.hasClients ? _scroll.offset : 0.0;
    return hitTerminalCell(
      buffer,
      widget.terminal.cols,
      local: local,
      scrollOffset: scroll,
      cell: size,
      anchorLineIndex: anchorLineIndex,
    );
  }

  void _mouseDown(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.mouse) return;
    if (event.buttons == kSecondaryMouseButton) {
      _selectionMenu(event.position);
      return;
    }
    if (event.buttons != kPrimaryMouseButton) return;
    _gridMouseHandledTap = true;
    final now = event.timeStamp;
    if (_lastMouseTapAt != null &&
        _lastMouseTapPos != null &&
        now >= _lastMouseTapAt! &&
        now - _lastMouseTapAt! <= kDoubleTapTimeout &&
        (event.position - _lastMouseTapPos!).distance <= 8.0) {
      _mouseTapCount = (_mouseTapCount % 3) + 1;
    } else {
      _mouseTapCount = 1;
    }
    _lastMouseTapAt = now;
    _lastMouseTapPos = event.position;
    _mousePointer = event.pointer;
    _mouseDownGlobal = event.position;
    _mouseDragging = false;
    _selectionAt = event.position;
    _stopSelectionScroll();

    final term = widget.terminal.terminal;
    final hit = _hitCell(event.position);
    _mouseAnchorHit = hit;
    if (_mouseTapCount == 1) {
      _mouseWordAnchor = null;
      _mouseLineAnchor = null;
      _selection.clear();
      return;
    }
    if (_mouseTapCount == 2) {
      _mouseLineAnchor = null;
      final word = hit == null || hit.trailing ? null : wordAt(term, hit.line, hit.startCol);
      _mouseWordAnchor = word;
      if (word != null) {
        _selection.select(word.start, word.end);
        _selectionFocus.requestFocus();
      } else {
        _selection.clear();
      }
      return;
    }
    _mouseWordAnchor = null;
    final lineRange = hit == null ? null : logicalLineAt(term, hit.line);
    _mouseLineAnchor = lineRange;
    if (lineRange != null) {
      _selection.select(lineRange.start, lineRange.end);
      _selectionFocus.requestFocus();
    } else {
      _selection.clear();
    }
  }

  void _mouseMove(PointerMoveEvent event) {
    if (event.pointer != _mousePointer) return;
    if ((event.buttons & kPrimaryMouseButton) == 0) {
      _mouseFinish(event.position, cancelled: false);
      return;
    }
    _selectionAt = event.position;
    if (_mouseTapCount == 1 && !_mouseDragging) {
      final start = _mouseDownGlobal;
      if (start == null || (event.position - start).distance < 3.0) return;
      _mouseDragging = true;
      // 選取不是 CLI 輸入：非控制裝置也能複製，且不喚起螢幕鍵盤或接管控制權。
      _selectionFocus.requestFocus();
    }
    _applyMouseDrag(event.position);
    _syncSelectionAutoScroll(event.position);
  }

  void _mouseUp(PointerUpEvent event) {
    if (event.pointer != _mousePointer) {
      if (event.kind == PointerDeviceKind.mouse) {
        scheduleMicrotask(() => _gridMouseHandledTap = false);
      }
      return;
    }
    _mouseFinish(event.position, cancelled: false);
  }

  void _mouseCancel(PointerCancelEvent event) {
    if (event.pointer != _mousePointer) return;
    _mouseFinish(event.position, cancelled: true);
  }

  void _mouseFinish(Offset position, {required bool cancelled}) {
    final wasDragging = _mouseDragging;
    final tapCount = _mouseTapCount;
    _mousePointer = null;
    _mouseDownGlobal = null;
    _mouseDragging = false;
    _stopSelectionScroll();
    scheduleMicrotask(() => _gridMouseHandledTap = false);
    if (cancelled) return;
    if (tapCount == 1) {
      if (wasDragging) {
        _applyMouseDrag(position);
        if (_selection.hasSelection) unawaited(_copySelection());
      } else {
        _selection.clear();
        if (widget.mine && (widget.direct || widget.onDirect != null)) {
          widget.onDirect?.call();
          widget.focusNode.requestFocus();
        }
      }
      return;
    }
    if (wasDragging) _applyMouseDrag(position);
    if (_selection.hasSelection) unawaited(_copySelection());
  }

  void _syncSelectionAutoScroll(Offset global) {
    final grid = _gridKey.currentContext?.findRenderObject();
    if (grid is! RenderBox || !_scroll.hasClients) {
      _stopSelectionScroll();
      return;
    }
    final dy = grid.globalToLocal(global).dy;
    if (dy < 0 || dy > grid.size.height) {
      _selectionScroll ??= Timer.periodic(const Duration(milliseconds: 24), (_) {
        final at = _selectionAt;
        if (at == null || !mounted) {
          _stopSelectionScroll();
          return;
        }
        _applyMouseDrag(at, scroll: true);
      });
    } else {
      _stopSelectionScroll();
    }
  }

  void _stopSelectionScroll() {
    _selectionScroll?.cancel();
    _selectionScroll = null;
    _selectionAt = null;
  }

  void _applyMouseDrag(Offset global, {bool scroll = false}) {
    if (scroll && _scroll.hasClients) {
      final grid = _gridKey.currentContext?.findRenderObject();
      if (grid is RenderBox) {
        final dy = grid.globalToLocal(global).dy;
        final delta = dy < 0
            ? dy.clamp(-48.0, 0.0)
            : dy > grid.size.height
            ? (dy - grid.size.height).clamp(0.0, 48.0)
            : 0.0;
        if (delta != 0) _scroll.jumpTo((_scroll.offset + delta).clamp(0.0, _scroll.position.maxScrollExtent));
      }
    }
    final term = widget.terminal.terminal;
    if (_mouseTapCount >= 3) {
      final anchorLine = _mouseLineAnchor;
      final hit = _hitCell(global);
      if (anchorLine != null && hit != null) {
        final next = extendLineSelection(term, anchorLine, hit.line);
        _selection.select(next.start, next.end);
      }
      return;
    }
    if (_mouseTapCount == 2) {
      final anchorWord = _mouseWordAnchor;
      final hit = _hitCell(global);
      if (anchorWord != null && hit != null) {
        final next = extendWordSelection(term, anchorWord, hit);
        _selection.select(next.start, next.end);
      }
      return;
    }
    final anchor = _mouseAnchorHit;
    if (anchor == null || !anchor.line.attached) return;
    final currentRange = _selection.range;
    final stayOnAnchorRow =
        currentRange == null ||
        (currentRange.start.line.index == anchor.line.index && currentRange.end.line.index == anchor.line.index);
    final current = _hitCell(global, anchorLineIndex: stayOnAnchorRow ? anchor.line.index : null);
    if (current == null) return;
    final resolved = resolveMouseSelection(term.buffer, widget.terminal.cols, anchor: anchor, current: current);
    if (resolved != null) {
      _selection.select(resolved.start, resolved.end);
    } else {
      _selection.clear();
    }
  }

  String _clipboardReadErrorText(Object error) {
    if ('$error'.contains('not available in the context')) {
      return '当前连接未使用 HTTPS，浏览器禁止读取剪贴板，请改用 HTTPS 或本机地址访问';
    }
    return '未获剪贴板读取权限，请在浏览器设置中允许访问剪贴板后重试';
  }

  String _clipboardWriteErrorText(Object error) {
    if ('$error'.contains('not available in the context')) {
      return '当前连接未使用 HTTPS，浏览器禁止写入剪贴板，请改用 HTTPS 或本机地址访问';
    }
    return '未获剪贴板写入权限，请在浏览器设置中允许访问剪贴板后重试';
  }

  Future<void> _writeClipboard(String text, {bool flashDone = false, bool fromMenu = false}) async {
    if (text.isEmpty) return;
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (flashDone && mounted) flash('已复制');
    } on Object catch (error) {
      final message = _clipboardWriteErrorText(error);
      if (fromMenu) throw _ClipboardMenuError(message);
      if (mounted) flash(message, duration: const Duration(milliseconds: 2800));
    }
  }

  /// 拷貝選到的字（照現在的選取先讀好字再放進剪貼簿）；[flashDone] 時拷好閃一下「已复制」。
  Future<void> _copySelection({bool flashDone = false, bool fromMenu = false}) =>
      _writeClipboard(_selection.text(widget.terminal.terminal), flashDone: flashDone, fromMenu: fromMenu);

  /// 把剪貼簿的字貼進終端（CLI 開了括號粘貼時包起來）。滑鼠的右鍵、快捷鍵貼上後進入直接鍵入（[direct]）；觸控的選單
  /// 只貼上，不叫出鍵盤（輸入卡、鍵帽列照舊能用）。
  Future<void> _paste({bool direct = false, bool fromMenu = false}) async {
    if (!widget.mine) return;
    ClipboardData? data;
    try {
      data = await Clipboard.getData(Clipboard.kTextPlain);
    } on Object catch (error) {
      final message = _clipboardReadErrorText(error);
      if (fromMenu) throw _ClipboardMenuError(message);
      if (mounted) flash(message, duration: const Duration(milliseconds: 2800));
      return;
    }
    if (!mounted || !widget.mine) return;
    final text = data?.text;
    if (text == null || text.isEmpty) {
      flash('剪贴板中没有文字', duration: const Duration(seconds: 2));
      return;
    }
    _selection.clear();
    if (direct) {
      widget.onDirect?.call();
      widget.focusNode.requestFocus();
    }
    widget.terminal.showCursor();
    widget.onInput(pasteData(text, bracketed: widget.terminal.terminal.bracketedPasteMode));
  }

  void _selectAll() {
    if (_selection.selectAll(widget.terminal.terminal)) {
      _selectionFocus.requestFocus();
    }
  }

  KeyEventResult _selectionKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    if (event.logicalKey == LogicalKeyboardKey.keyC &&
        (keyboard.isControlPressed || keyboard.isMetaPressed) &&
        _selection.hasSelection) {
      unawaited(_copySelection(flashDone: true));
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyV &&
        (keyboard.isMetaPressed || (keyboard.isControlPressed && keyboard.isShiftPressed))) {
      if (widget.mine) unawaited(_paste(direct: true));
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape && _selection.hasSelection) {
      _selection.clear();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _selectionMenu(Offset global) {
    final at = overlayPoint(context, global);
    final term = widget.terminal.terminal;
    _ownMenuOpen = true;
    showContextMenu(
      context,
      x: at.dx,
      y: at.dy,
      keepFocus: true,
      onClose: () => _ownMenuOpen = false,
      items: [
        if (_selection.hasSelection)
          MenuEntry(
            id: 'copy',
            label: '复制',
            icon: TapIcon.copy,
            run: () => _copySelection(flashDone: true, fromMenu: true),
          ),
        MenuEntry(
          id: 'paste',
          label: '粘贴',
          icon: TapIcon.clipboardPaste,
          disabled: !widget.mine,
          run: () => _paste(direct: true, fromMenu: true),
        ),
        MenuEntry(
          id: 'select-all',
          label: '全选',
          icon: TapIcon.squareDashed,
          disabled: !hasTerminalContent(term),
          run: _selectAll,
        ),
      ],
    );
  }

  void _readerMenu(Offset global) {
    final readerState = _readerKey.currentState;
    if (readerState == null) return;
    final at = overlayPoint(context, global);
    final selected = readerState.selectedText;
    _ownMenuOpen = true;
    showContextMenu(
      context,
      x: at.dx,
      y: at.dy,
      keepFocus: true,
      onClose: () => _ownMenuOpen = false,
      items: [
        if (selected.isNotEmpty)
          MenuEntry(
            id: 'copy',
            label: '复制',
            icon: TapIcon.copy,
            run: () => _writeClipboard(selected, flashDone: true, fromMenu: true),
          ),
        MenuEntry(
          id: 'paste',
          label: '粘贴',
          icon: TapIcon.clipboardPaste,
          disabled: !widget.mine,
          run: () => _paste(direct: true, fromMenu: true),
        ),
        MenuEntry(
          id: 'select-all',
          label: '全选',
          icon: TapIcon.squareDashed,
          disabled: !readerState.hasContent,
          run: readerState.selectAll,
        ),
      ],
    );
  }

  /// 閱讀版裡滑鼠按下的位置（左鍵判斷單擊，右鍵打開自訂選單）。
  Offset? _readerPress;

  void _readerDown(PointerDownEvent event) {
    if (event.kind == PointerDeviceKind.mouse && event.buttons == kSecondaryMouseButton) {
      _readerPress = null;
      _readerMenu(event.position);
      return;
    }
    _readerPress = event.kind == PointerDeviceKind.mouse && event.buttons == kPrimaryMouseButton
        ? event.position
        : null;
  }

  /// 滑鼠在閱讀版裡按一下（沒拖動）：跟點終端一樣（直接鍵入、焦點放回終端）。選字的那一層認出這一下時拿走了焦點，這裡在它
  /// 之後放回來；拖動選了字的不放（焦點在選字那一層，還在終端裡面：打的字照樣送進終端，⌘C、Ctrl+C 拷貝選到的字）。
  void _readerUp(PointerUpEvent event) {
    final press = _readerPress;
    _readerPress = null;
    if (press == null || (event.position - press).distance > kPrecisePointerPanSlop) return;
    // 放開時選字的那一層才認出這一下、要走焦點（在這之後）：等這一下處理完再放回終端。
    scheduleMicrotask(() {
      if (!mounted) return;
      if (widget.mine) widget.onDirect?.call();
      if (widget.direct && widget.mine) widget.focusNode.requestFocus();
    });
  }

  /// 游標在這個元件裡的位置（組字的候選框、輸入法照它放）；看不到時 null。
  Rect? _cursorRect(CellSize cell, double scale) {
    if (!_scroll.hasClients) return null;
    final term = widget.terminal.terminal;
    final buffer = term.buffer;
    final x = buffer.cursorX * cell.width * scale;
    final y = (buffer.absoluteCursorY * cell.height - _scroll.position.pixels) * scale;
    return Rect.fromLTWH(x, y, cell.width * scale, cell.height * scale);
  }
}

/// 游標的樣子：一條線（有焦點）、閃爍中暗下來的那一下、空心的一格（沒有焦點）。
enum _Cursor { bar, off, outline }

class _TerminalScrollbar extends StatelessWidget {
  const _TerminalScrollbar({required this.controller, required this.child, this.enabled = true});

  final ScrollController controller;
  final Widget child;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final behavior = ScrollConfiguration.of(context);
    return RawScrollbar(
      controller: controller,
      interactive: !touch && enabled,
      thumbVisibility: !touch && enabled,
      thickness: (touch ? 4 : 6) * px,
      minThumbLength: 28 * px,
      crossAxisMargin: touch ? 0 : 4 * px,
      padding: EdgeInsets.zero,
      radius: Radius.circular(TapSizes.radiusPill),
      thumbColor: TapTheme.colorsOf(context).termFg.withValues(alpha: touch ? 0.22 : 0.32),
      fadeDuration: const Duration(milliseconds: 300),
      timeToFade: const Duration(milliseconds: 800),
      child: ScrollConfiguration(
        behavior: behavior.copyWith(
          scrollbars: false,
          dragDevices: touch
              ? {...behavior.dragDevices, PointerDeviceKind.mouse}
              : behavior.dragDevices.difference(const {PointerDeviceKind.mouse}),
        ),
        child: Padding(
          padding: EdgeInsets.only(right: touch ? 0 : scrollGutter(touch: false) * px),
          child: child,
        ),
      ),
    );
  }
}

/// 可以捲回的終端網格（xterm.js 的 viewport 與畫面）：捲動區是整份緩衝（保留的歷史加上畫面），看得到的高度是 PTY 的
/// 容器高度，停在最下面時跟著新輸出走。
class _GridView extends StatelessWidget {
  const _GridView({
    required this.gridKey,
    required this.selection,
    required this.selectionColor,
    this.clampSelectionToContent = false,
    required this.terminal,
    required this.controller,
    required this.cell,
    required this.fontSize,
    required this.face,
    required this.metrics,
    required this.palette,
    required this.dpr,
    required this.cursor,
    required this.composing,
    required this.scrollable,
    required this.onScroll,
    this.initialFraction,
  });

  final GlobalKey gridKey;
  final TerminalSelection selection;
  final Color selectionColor;
  final bool clampSelectionToContent;
  final SessionTerminal terminal;
  final ScrollController controller;
  final CellSize cell;
  final double fontSize;
  final TapFace face;
  final MonoMetrics metrics;
  final TerminalPalette palette;
  final double dpr;
  final _Cursor cursor;
  final String? composing;
  final bool scrollable;
  final ValueChanged<ScrollMetrics> onScroll;
  final double? initialFraction;

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification.depth == 0) onScroll(notification.metrics);
        return false;
      },
      child: Scrollable(
        controller: controller,
        physics: scrollable ? null : const NeverScrollableScrollPhysics(),
        viewportBuilder: (context, offset) {
          final c = TapTheme.colorsOf(context);
          final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
          return _TerminalGrid(
            key: gridKey,
            selection: selection,
            selectionColor: selectionColor,
            clampSelectionToContent: clampSelectionToContent,
            initialFraction: initialFraction,
            terminal: terminal,
            offset: offset,
            cell: cell,
            fontSize: fontSize,
            face: face,
            metrics: metrics,
            palette: palette,
            composingBorder: c.borderStrong,
            px: px,
            dpr: dpr,
            cursor: cursor,
            composing: composing,
          );
        },
      ),
    );
  }
}

class _TerminalGrid extends LeafRenderObjectWidget {
  const _TerminalGrid({
    super.key,
    required this.selection,
    required this.selectionColor,
    required this.clampSelectionToContent,
    required this.terminal,
    required this.offset,
    required this.cell,
    required this.fontSize,
    required this.face,
    required this.metrics,
    required this.palette,
    required this.composingBorder,
    required this.px,
    required this.dpr,
    required this.cursor,
    required this.composing,
    this.initialFraction,
  });

  final TerminalSelection selection;
  final Color selectionColor;
  final bool clampSelectionToContent;
  final SessionTerminal terminal;
  final ViewportOffset offset;
  final CellSize cell;
  final double fontSize;
  final TapFace face;
  final MonoMetrics metrics;
  final TerminalPalette palette;
  final Color composingBorder;
  final double px;
  final double dpr;
  final _Cursor cursor;
  final String? composing;
  final double? initialFraction;

  @override
  _RenderTerminalGrid createRenderObject(BuildContext context) => _RenderTerminalGrid(
    selection: selection,
    selectionColor: selectionColor,
    clampSelectionToContent: clampSelectionToContent,
    initialFraction: initialFraction,
    terminal: terminal,
    offset: offset,
    cell: cell,
    fontSize: fontSize,
    face: face,
    metrics: metrics,
    palette: palette,
    composingBorder: composingBorder,
    px: px,
    dpr: dpr,
    cursor: cursor,
    composing: composing,
  );

  @override
  void updateRenderObject(BuildContext context, _RenderTerminalGrid renderObject) {
    renderObject
      ..selectionColor = selectionColor
      ..clampSelectionToContent = clampSelectionToContent
      ..terminal = terminal
      ..offset = offset
      ..cell = cell
      ..fontSize = fontSize
      ..face = face
      ..metrics = metrics
      ..palette = palette
      ..composingBorder = composingBorder
      ..px = px
      ..dpr = dpr
      ..cursor = cursor
      ..composing = composing;
  }
}

/// 一格解出來的樣子：字色、底色（null 是終端的底，不畫）與字形。
class _CellLook {
  const _CellLook(this.fg, this.bg, this.flags);

  final Color fg;
  final Color? bg;

  /// 粗體、斜體、底線、刪除線、看不見（CellAttr 的位元）。
  final int flags;

  bool get bold => flags & CellAttr.bold != 0;
  bool get italic => flags & CellAttr.italic != 0;
  bool get underline => flags & CellAttr.underline != 0;
  bool get strike => flags & CellAttr.strikethrough != 0;
  bool get invisible => flags & CellAttr.invisible != 0;

  @override
  bool operator ==(Object other) => other is _CellLook && other.fg == fg && other.bg == bg && other.flags == flags;

  @override
  int get hashCode => Object.hash(fg, bg, flags);
}

const _lookFlags = CellAttr.bold | CellAttr.italic | CellAttr.underline | CellAttr.strikethrough | CellAttr.invisible;

/// 框線、方塊與 powerline 的符號：xterm 當成畫出來的底色，不調對比。
bool _drawsBackground(int code) => (code >= 0x2500 && code <= 0x259f) || (code >= 0xe0a4 && code <= 0xe0d6);

/// 字形落在格子上的字（Inconsolata 有、寬度剛好一格）：可以跟前後的字一起排成一段。其他的（符號、表情、寬字元）一格一格
/// 畫在自己的位置，字形比格子寬也不會把後面的字推開。框線與方塊不照字型畫（見 [isBoxGlyph]）。
bool _onGrid(int code) => code < 0x7f || (code >= 0xa0 && code < 0x180) || code == 0x2026;

/// 快取的原生段落包裝：淘汰或整批清除時先標記 [disposed]，已編譯列持有的直接參照絕不會誤用已釋放的 C++ 物件。
class _CachedParagraph {
  _CachedParagraph(this.paragraph);

  final ui.Paragraph paragraph;
  var disposed = false;

  void dispose() {
    if (disposed) return;
    disposed = true;
    paragraph.dispose();
  }
}

class _CompiledBgRect {
  const _CompiledBgRect(this.startCol, this.cellCount, this.color);

  final int startCol;
  final int cellCount;
  final Color color;
}

class _CompiledTextRun {
  _CompiledTextRun(this.startCol, this.text, this.look, this.paragraph);

  final int startCol;
  final String text;
  final _CellLook look;
  _CachedParagraph? paragraph;
}

class _CompiledBoxGlyph {
  const _CompiledBoxGlyph(this.glyph, this.fg, this.startCol, this.cellCount);

  final int glyph;
  final Color fg;
  final int startCol;
  final int cellCount;
}

/// 一列終端緩衝編譯出的繪製指令與 32 位元儲存格快照（每格 4 個 32 位元整數：字色、底色、屬性、字元與寬度）。
class _CompiledTerminalRow {
  const _CompiledTerminalRow({
    required this.cols,
    required this.cells,
    required this.bgRects,
    required this.textRuns,
    required this.boxGlyphs,
  });

  final int cols;
  final Int32List cells;
  final List<_CompiledBgRect> bgRects;
  final List<_CompiledTextRun> textRuns;
  final List<_CompiledBoxGlyph> boxGlyphs;

  bool matches(BufferLine line, int count, int cols) {
    if (this.cols != cols) return false;
    final ints = count * 4;
    final snap = cells;
    if (snap.length != ints) return false;
    final raw = line.data;
    if (raw.length < ints) return false;
    for (var i = 0; i < ints; i++) {
      if (snap[i] != raw[i]) return false;
    }
    return true;
  }
}

/// 畫終端網格（RenderBox）：只畫看得到的那幾列，一段樣式相同的字排成一個段落（快取起來，沒變的列不重新排版）。
/// 測試用：終端的網格一共新排了幾個段落（快取裡沒有、照字重排的）。
@visibleForTesting
int debugTerminalParagraphs = 0;

/// 測試用：終端網格一共重新編譯了幾列（快取命中時不增加）。
@visibleForTesting
int debugTerminalRowCompiles = 0;

/// 終端的網格。段落照（字、樣式）快取著，字型換了（Flutter 網頁版向後端要的後備字型到了，「❯」「⏸」這類打包的字型
/// 沒有的字）要整份丟掉重排：快取裡的是後備字型還沒到時排的，不丟掉會讓缺字一直顯示空白。
/// [RelayoutWhenSystemFontsChangeMixin] 在字型換了的下一格叫
/// [systemFontsDidChange]。
class _RenderTerminalGrid extends RenderBox with RelayoutWhenSystemFontsChangeMixin {
  _RenderTerminalGrid({
    required this.selection,
    required this._selectionColor,
    required this._clampSelectionToContent,
    required this._terminal,
    required this._offset,
    required this._cell,
    required this._fontSize,
    required this._face,
    required this._metrics,
    required this._palette,
    required this._composingBorder,
    required this._px,
    required this._dpr,
    required this._cursor,
    required this._composing,
    this.initialFraction,
  });

  final TerminalSelection selection;
  Color _selectionColor;
  set selectionColor(Color value) {
    if (_selectionColor == value) return;
    _selectionColor = value;
    markNeedsPaint();
  }

  bool _clampSelectionToContent;
  set clampSelectionToContent(bool value) {
    if (_clampSelectionToContent == value) return;
    _clampSelectionToContent = value;
    if (selection.hasSelection) markNeedsPaint();
  }

  double? initialFraction;

  SessionTerminal _terminal;
  set terminal(SessionTerminal value) {
    if (value == _terminal) return;
    if (attached) _terminal.removeListener(_changed);
    _terminal = value;
    if (attached) _terminal.addListener(_changed);
    _rowCache.clear();
    _stick = true;
    _highWaterLines = 0;
    _lastPtyCols = 0;
    _lastPtyRows = 0;
    _lastViewport = 0;
    _lastCellHeight = null;
    _buffer = null;
    _anchor = null;
    markNeedsLayout();
  }

  ViewportOffset _offset;
  set offset(ViewportOffset value) {
    if (value == _offset) return;
    if (attached) _offset.removeListener(_scrolled);
    _offset = value;
    if (attached) _offset.addListener(_scrolled);
    markNeedsLayout();
  }

  CellSize _cell;
  set cell(CellSize value) {
    if (value == _cell) return;
    _cell = value;
    _looks.clear();
    _clearParagraphs();
    markNeedsLayout();
  }

  double _fontSize;
  set fontSize(double value) {
    if (value == _fontSize) return;
    _fontSize = value;
    _clearParagraphs();
    markNeedsLayout();
  }

  /// 等寬字體（設定換了：快取的段落都是舊的字）與它的量法（基線照它算）。
  TapFace _face;
  set face(TapFace value) {
    if (value == _face) return;
    _face = value;
    _clearParagraphs();
    markNeedsPaint();
  }

  MonoMetrics _metrics;
  set metrics(MonoMetrics value) {
    if (value == _metrics) return;
    _metrics = value;
    markNeedsPaint();
  }

  TerminalPalette _palette;
  set palette(TerminalPalette value) {
    if (identical(value, _palette) ||
        (value.background == _palette.background &&
            value.foreground == _palette.foreground &&
            listEquals(value.ansi, _palette.ansi))) {
      return;
    }
    _palette = value;
    _looks.clear();
    _clearParagraphs();
    markNeedsPaint();
  }

  Color _composingBorder;
  set composingBorder(Color value) {
    if (value == _composingBorder) return;
    _composingBorder = value;
    markNeedsPaint();
  }

  double _px;
  set px(double value) {
    if (value == _px) return;
    _px = value;
    markNeedsPaint();
  }

  double _dpr;
  set dpr(double value) {
    if (value == _dpr) return;
    _dpr = value;
    _rowCache.clear();
    markNeedsPaint();
  }

  _Cursor _cursor;
  set cursor(_Cursor value) {
    if (value == _cursor) return;
    _cursor = value;
    markNeedsPaint();
  }

  String? _composing;
  set composing(String? value) {
    if (value == _composing) return;
    _composing = value;
    markNeedsPaint();
  }

  /// 停在最下面：新輸出來了跟著走。
  var _stick = true;

  /// 上一次排版時看得到的第一列（那一列的物件與它的索引）：保留的歷史滿了、最上面的列被丟掉時，照它把捲動位置往上挪，
  /// 看著的那幾列不跟著跑。
  BufferLine? _anchor;
  var _anchorIndex = 0;
  double _viewport = 0;
  double _maxScroll = 0;
  Object? _buffer;
  var _highWaterLines = 0;
  var _lastPtyCols = 0;
  var _lastPtyRows = 0;
  double _lastViewport = 0;
  double? _lastCellHeight;

  @override
  bool get isRepaintBoundary => true;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _terminal.addListener(_changed);
    selection.addListener(markNeedsPaint);
    _offset.addListener(_scrolled);
  }

  @override
  void detach() {
    _terminal.removeListener(_changed);
    selection.removeListener(markNeedsPaint);
    _offset.removeListener(_scrolled);
    super.detach();
  }

  @override
  void dispose() {
    _clearParagraphs();
    super.dispose();
  }

  @override
  void systemFontsDidChange() {
    _clearParagraphs();
    super.systemFontsDidChange();
    markNeedsPaint();
  }

  void _changed() => markNeedsLayout();

  void _scrolled() {
    _stick = _offset.pixels >= _maxScroll - 0.5;
    markNeedsPaint();
  }

  @override
  bool hitTestSelf(Offset position) => true;

  static bool _hasLineContent(BufferLine line, int cols) {
    final count = math.min(line.length, cols);
    for (var col = 0; col < count; col++) {
      final code = line.getCodePoint(col);
      if (code != 0 && code != 0x20) return true;
      if (line.getBackground(col) != 0) return true;
    }
    return false;
  }

  /// 計算當下原始有效列數（至少涵蓋游標列與最後一列有文字或底色的列）：
  /// 終端緩衝區為湊足遠端 PTY 高度而在游標下方補齊的尾部空白列不應撐大捲動範圍，
  /// 避免手機鍵盤縮小視口時先捲進底部空白、待 PTY 回傳較小列數後再跳回下方。
  int _rawEffectiveLineCount(Terminal term) {
    final lines = term.buffer.lines;
    final total = lines.length;
    if (total == 0) return 0;
    final cursor = term.buffer.absoluteCursorY.clamp(0, total - 1);
    var last = cursor;
    for (var index = total - 1; index > cursor; index--) {
      if (_hasLineContent(lines[index], term.viewWidth)) {
        last = index;
        break;
      }
    }
    return last + 1;
  }

  @override
  void performLayout() {
    size = constraints.biggest;
    final term = _terminal.terminal;
    final lines = term.buffer.lines;
    final height = _cell.height;
    final previousHeight = _lastCellHeight;
    _lastCellHeight = height;
    final previousMax = _maxScroll;
    final replaced = _buffer != null && !identical(_buffer, term.buffer);
    _buffer = term.buffer;
    // 可視高度由本機容器決定；PTY 的列數稍後才回報，不應讓鍵盤收合分成兩段跳動。
    _viewport = size.height;
    // 非同步重畫（游標上移並先抹除底部再補寫）期間保留有效列數高水位，防止捲動高度在單一重畫拆框間先縮後漲；
    // 但在換緩衝、全螢幕、欄數改變、PTY 或本機視口縮小（如彈出鍵盤）或全清屏時立即重設。
    final raw = _rawEffectiveLineCount(term);
    if (replaced ||
        term.isUsingAltBuffer ||
        term.viewWidth != _lastPtyCols ||
        term.viewHeight < _lastPtyRows ||
        _viewport < _lastViewport - 0.5 ||
        (raw <= 2 && term.buffer.scrollBack == 0)) {
      _highWaterLines = raw;
    } else {
      _highWaterLines = math.min(lines.length, math.max(_highWaterLines, raw));
    }
    final effectiveLines = math.min(lines.length, math.max(raw, _highWaterLines));
    _lastPtyCols = term.viewWidth;
    _lastPtyRows = term.viewHeight;
    _lastViewport = _viewport;
    _maxScroll = math.max(0, effectiveLines * height - _viewport);
    if (initialFraction case final fraction?) {
      initialFraction = null;
      _offset.correctBy(fraction * _maxScroll - _offset.pixels);
      _stick = fraction >= 1;
      _anchor = null;
    }
    final scrolling = _offset is ScrollPosition && (_offset as ScrollPosition).isScrollingNotifier.value;
    if (!_stick) {
      final anchor = _anchor;
      if (replaced) {
        // 背景補齊回放會整份換緩衝；新增的較早歷史不能把正在閱讀的位置移走。
        final next = (_offset.pixels + _maxScroll - previousMax).clamp(0.0, _maxScroll);
        _offset.correctBy(next - _offset.pixels);
      } else if (anchor != null && anchor.attached) {
        final moved = anchor.index - _anchorIndex;
        if (previousHeight != null && previousHeight != height && !scrolling) {
          final subRow = (_offset.pixels - _anchorIndex * previousHeight).clamp(0.0, previousHeight);
          final next = (anchor.index * height + subRow * (height / previousHeight)).clamp(0.0, _maxScroll);
          _offset.correctBy(next - _offset.pixels);
        } else if (moved != 0) {
          _offset.correctBy(moved * height);
        }
      } else if (!replaced && _anchor != null) {
        _stick = true;
      }
    }
    // 先完成錨點與停底位置的修正，再讓捲動活動看到新範圍；順序相反會以舊位置啟動回彈，
    // 下一格又把已停底的內容拉走。鍵盤收合與 PTY 重畫都會重複觸發這條路徑。
    // 拖動或回彈期間的位置由捲動活動保管。終端每格重畫都強制停底，會與 iOS 的彈簧輪流改位置。
    if (_stick && !scrolling && _offset.pixels != _maxScroll) _offset.correctBy(_maxScroll - _offset.pixels);
    _offset.applyViewportDimension(_viewport);
    // ScrollPosition 可能先依新範圍修正歷史閱讀位置，下一輪才接受尺寸並通知捲動活動。
    for (var attempt = 0; attempt < 10; attempt++) {
      if (_offset.applyContentDimensions(0, _maxScroll)) break;
      assert(attempt < 9, '終端捲動範圍無法收斂');
    }
    final first = math.max(0, math.min(lines.length - 1, (_offset.pixels / height).floor()));
    _anchor = lines.length > 0 ? lines[first] : null;
    _anchorIndex = first;
  }

  // ── 樣式與段落 ──

  /// 一格的編碼（字色、底色、屬性、是不是框線）解出來的樣子，快取起來（字對底色的調整要算幾輪）。
  final _looks = <(int, int, int, bool), _CellLook>{};

  _CellLook _look(int fgValue, int bgValue, int attrs, int code) {
    final box = _drawsBackground(code);
    final key = (fgValue, bgValue, attrs, box);
    final known = _looks[key];
    if (known != null) return known;
    if (_looks.length > 4000) _looks.clear();
    final look = _resolve(fgValue, bgValue, attrs, box);
    _looks[key] = look;
    return look;
  }

  /// xterm.js DOM 繪製的上色（DomRendererRowFactory）：反白對調、粗體的前 8 色換亮色、字對底色調到夠清楚（淡色的字一半）。
  /// 反白而前景是預設色時，xterm.js 拿終端的前景色去比（不是對調後的底色），夠清楚才用終端的底色當字色：照它畫。
  _CellLook _resolve(int fgValue, int bgValue, int attrs, bool box) {
    final palette = _palette;
    final inverse = attrs & CellAttr.inverse != 0;
    final dim = attrs & CellAttr.faint != 0;
    var fg = fgValue;
    var bg = bgValue;
    if (inverse) {
      fg = bgValue;
      bg = fgValue;
    }
    final Color resolvedBg;
    Color? drawnBg;
    switch (bg & CellColor.typeMask) {
      case CellColor.normal:
        resolvedBg = inverse ? palette.foreground : palette.background;
        if (inverse) drawnBg = resolvedBg;
      case CellColor.named || CellColor.palette:
        resolvedBg = ansiColor(bg & 0xff, palette);
        drawnBg = resolvedBg;
      default:
        resolvedBg = Color(0xff000000 | (bg & CellColor.valueMask));
        drawnBg = resolvedBg;
    }
    final ratio = dim ? 2.25 : 4.5;
    Color contrast(Color color) => box ? color : ensureContrast(color, resolvedBg, ratio);
    final Color color;
    switch (fg & CellColor.typeMask) {
      case CellColor.named || CellColor.palette:
        var index = fg & 0xff;
        if (attrs & CellAttr.bold != 0 && index < 8) index += 8;
        color = contrast(ansiColor(index, palette));
      case CellColor.normal:
        final adjusted = contrast(palette.foreground);
        color = adjusted != palette.foreground ? adjusted : (inverse ? palette.background : palette.foreground);
      default:
        color = contrast(Color(0xff000000 | (fg & CellColor.valueMask)));
    }
    // 淡色（`.xterm-dim`）：整段半透明，字與底色一起。
    return _CellLook(
      dim ? color.withValues(alpha: color.a * 0.5) : color,
      drawnBg == null ? null : (dim ? drawnBg.withValues(alpha: 0.5) : drawnBg),
      attrs & _lookFlags,
    );
  }

  static const _maxCachedRows = 256;

  final _paragraphs = <(String, _CellLook), _CachedParagraph>{};
  final _rowCache = <BufferLine, _CompiledTerminalRow>{};
  final _bgPaint = Paint();

  int get cachedParagraphCount => _paragraphs.length;

  int get cachedRowCount => _rowCache.length;

  void _clearParagraphs() {
    for (final entry in _paragraphs.values) {
      entry.dispose();
    }
    _paragraphs.clear();
    _rowCache.clear();
  }

  /// 一段字排成段落：設定的等寬字體（中文用它的後備字型），所有段落用同一條基線（strut 照等寬字型的高）。有連字的
  /// 字型關掉連字（網頁端的 xterm 一格一格畫，`=>` 不會連成一個字形）。
  _CachedParagraph _cachedParagraph(String text, _CellLook look) {
    final key = (text, look);
    final known = _paragraphs.remove(key);
    if (known != null) {
      _paragraphs[key] = known;
      return known;
    }
    if (_paragraphs.length >= 3000) _paragraphs.remove(_paragraphs.keys.first)?.dispose();
    debugTerminalParagraphs += 1;
    final builder =
        ui.ParagraphBuilder(
            ui.ParagraphStyle(
              maxLines: 1,
              strutStyle: ui.StrutStyle(
                fontFamily: _face.family,
                fontSize: _fontSize,
                height: _cell.height / _fontSize,
                leadingDistribution: TextLeadingDistribution.even,
                forceStrutHeight: true,
              ),
            ),
          )
          ..pushStyle(
            ui.TextStyle(
              color: look.fg,
              fontFamily: _face.family,
              fontFamilyFallback: _face.fallback,
              fontSize: _fontSize,
              fontWeight: look.bold ? FontWeight.w700 : FontWeight.w400,
              fontStyle: look.italic ? FontStyle.italic : FontStyle.normal,
              fontVariations: _face.variable ? [FontVariation('wght', look.bold ? 700 : 400)] : null,
              fontFeatures: _face.ligatures ? const [FontFeature.disable('calt'), FontFeature.disable('liga')] : null,
              decoration: TextDecoration.combine([
                if (look.underline) TextDecoration.underline,
                if (look.strike) TextDecoration.lineThrough,
              ]),
              decorationColor: look.fg,
            ),
          )
          ..addText(text);
    final paragraph = builder.build()..layout(const ui.ParagraphConstraints(width: double.infinity));
    final entry = _CachedParagraph(paragraph);
    _paragraphs[key] = entry;
    return entry;
  }

  ui.Paragraph _paragraph(String text, _CellLook look) => _cachedParagraph(text, look).paragraph;

  /// 字的基線離一列頂端多遠：照 CSS 的 half-leading（上下高度各自取整，跟網頁端量到的一樣）。
  double get _baseline => cellBaseline(_fontSize, _cell.height, metrics: _metrics);

  double _snap(double value) => (value * _dpr).roundToDouble() / _dpr;

  @override
  void paint(PaintingContext context, Offset offset) {
    final canvas = context.canvas;
    final term = _terminal.terminal;
    final lines = term.buffer.lines;
    final height = _cell.height;
    final pixels = _offset.pixels;
    canvas.save();
    canvas.clipRect(offset & Size(size.width, _viewport));
    if (lines.length > 0) {
      final first = math.max(0, math.min(lines.length - 1, (pixels / height).floor()));
      final last = math.max(0, math.min(lines.length - 1, ((pixels + _viewport) / height).floor()));
      final baseline = _baseline;
      for (var index = first; index <= last; index++) {
        final top = _snap(offset.dy + index * height - pixels);
        _paintLine(canvas, Offset(offset.dx, top), lines[index], term.viewWidth, baseline);
      }
      // 框線與方塊每一列收起來，整個畫面一起畫（同一個顏色一次）：都在自己的格子裡，畫在字與底色之後，不會被蓋住。
      if (!_glyphs.isEmpty) _glyphs.paint(canvas);
    }
    final selected = selection.range;
    if (selected != null) {
      final first = math.max(selected.start.line.index, (pixels / height).floor());
      final last = math.min(selected.end.line.index, ((pixels + _viewport) / height).ceil());
      final highlight = Paint()..color = _selectionColor;
      for (var index = first; index <= last && index < lines.length; index++) {
        final columns = selection.columns(
          lines[index],
          term.viewWidth,
          buffer: term.buffer,
          clampToContent: _clampSelectionToContent,
        );
        if (columns == null || columns.end <= columns.start) continue;
        final top = _snap(offset.dy + index * height - pixels);
        final left = offset.dx + columns.start * _cell.width;
        final right = offset.dx + columns.end * _cell.width;
        canvas.drawRect(Rect.fromLTRB(_snap(left), top, _snap(right), top + height), highlight);
      }
    }
    _paintCursor(canvas, offset, pixels);
    canvas.restore();
  }

  List<Rect> debugSelectionRectsInGlobal() {
    final selected = selection.range;
    if (selected == null || !hasSize) return const [];
    final term = _terminal.terminal;
    final lines = term.buffer.lines;
    final height = _cell.height;
    final pixels = _offset.pixels;
    final first = math.max(selected.start.line.index, (pixels / height).floor());
    final last = math.min(selected.end.line.index, ((pixels + _viewport) / height).ceil());
    final toGlobal = getTransformTo(null);
    final result = <Rect>[];
    for (var index = first; index <= last && index < lines.length; index++) {
      final columns = selection.columns(
        lines[index],
        term.viewWidth,
        buffer: term.buffer,
        clampToContent: _clampSelectionToContent,
      );
      if (columns == null || columns.end <= columns.start) continue;
      final top = _snap(index * height - pixels);
      final left = _snap(columns.start * _cell.width);
      final right = _snap(columns.end * _cell.width);
      result.add(MatrixUtils.transformRect(toGlobal, Rect.fromLTRB(left, top, right, top + height)));
    }
    return result;
  }

  _CompiledTerminalRow _compileRow(BufferLine line, int count, int cols) {
    debugTerminalRowCompiles += 1;
    final raw = line.data;
    final ints = count * 4;
    final snapshot = Int32List(ints);
    for (var i = 0; i < ints; i++) {
      snapshot[i] = raw[i];
    }

    final bgRects = <_CompiledBgRect>[];
    final textRuns = <_CompiledTextRun>[];
    final boxGlyphs = <_CompiledBoxGlyph>[];

    void addBg(int startCol, int cellCount, Color color) {
      if (bgRects.isNotEmpty) {
        final last = bgRects.last;
        if (last.startCol + last.cellCount == startCol && last.color == color) {
          bgRects[bgRects.length - 1] = _CompiledBgRect(last.startCol, last.cellCount + cellCount, color);
          return;
        }
      }
      bgRects.add(_CompiledBgRect(startCol, cellCount, color));
    }

    var runStart = 0;
    _CellLook? runLook;
    final text = StringBuffer();
    var runCells = 0;
    void flush() {
      final look = runLook;
      if (look == null || runCells == 0) return;
      if (look.bg != null) {
        addBg(runStart, runCells, look.bg!);
      }
      var string = text.toString();
      final decorated = look.underline || look.strike;
      if (!look.invisible && (decorated || string.trim().isNotEmpty)) {
        // 底線、刪除線畫不到空白底下：換成不換行的空白。
        if (decorated) string = string.replaceAll(' ', ' ');
        textRuns.add(_CompiledTextRun(runStart, string, look, _cachedParagraph(string, look)));
      }
      text.clear();
      runCells = 0;
      runLook = null;
    }

    // 框線、方塊自己畫（ui/box_glyphs.dart，網頁端 xterm.js 的 customGlyphs）：同一個字元、同一個樣子連著的整格寬橫線與
    // 方塊併成一段；底色照一般的字畫，線收進 [_glyphs]，整個畫面畫完一起畫（[paint]）。
    var glyph = 0;
    _CellLook? glyphLook;
    var glyphStart = 0;
    var glyphCells = 0;
    void flushGlyph() {
      final look = glyphLook;
      if (look == null || glyphCells == 0) return;
      if (look.bg != null) {
        addBg(glyphStart, glyphCells, look.bg!);
      }
      if (!look.invisible) {
        boxGlyphs.add(_CompiledBoxGlyph(glyph, look.fg, glyphStart, glyphCells));
      }
      glyphCells = 0;
      glyphLook = null;
    }

    var wide = false;
    for (var col = 0; col < count; col++) {
      final code = line.getCodePoint(col);
      // 寬字元的後半格（xterm 記成 0）跳過；沒寫過的格子也是 0，照前一格是不是寬字元分（沒寫過的是空白）。
      if (wide) {
        wide = false;
        if (code == 0) continue;
      }
      final cells = line.getWidth(col) == 2 ? 2 : 1;
      wide = cells == 2;
      final char = code == 0 ? 0x20 : code;
      final look = _look(line.getForeground(col), line.getBackground(col), line.getAttributes(col), char);
      if (cells == 1 && isBoxGlyph(char)) {
        flush();
        if (glyphCells > 0 && char == glyph && look == glyphLook && BoxGlyphs.mergeable(char)) {
          glyphCells++;
          continue;
        }
        flushGlyph();
        glyph = char;
        glyphLook = look;
        glyphStart = col;
        glyphCells = 1;
        continue;
      }
      flushGlyph();
      if (cells == 2 || !_onGrid(char)) {
        flush();
        runStart = col;
        runLook = look;
        text.writeCharCode(char);
        runCells = cells;
        flush();
        continue;
      }
      if (look != runLook) {
        flush();
        runStart = col;
        runLook = look;
      }
      text.writeCharCode(char);
      runCells++;
    }
    flush();
    flushGlyph();

    return _CompiledTerminalRow(
      cols: cols,
      cells: snapshot,
      bgRects: bgRects.isEmpty ? const [] : bgRects,
      textRuns: textRuns.isEmpty ? const [] : textRuns,
      boxGlyphs: boxGlyphs.isEmpty ? const [] : boxGlyphs,
    );
  }

  void _paintCompiledRow(Canvas canvas, Offset origin, _CompiledTerminalRow row, double baseline) {
    final width = _cell.width;
    final height = _cell.height;
    final bgRects = row.bgRects;
    for (var i = 0; i < bgRects.length; i++) {
      final bg = bgRects[i];
      final left = origin.dx + bg.startCol * width;
      _bgPaint.color = bg.color;
      canvas.drawRect(
        Rect.fromLTRB(_snap(left), origin.dy, _snap(left + bg.cellCount * width), origin.dy + height),
        _bgPaint,
      );
    }
    final textRuns = row.textRuns;
    for (var i = 0; i < textRuns.length; i++) {
      final run = textRuns[i];
      var entry = run.paragraph;
      if (entry == null || entry.disposed) {
        entry = _cachedParagraph(run.text, run.look);
        run.paragraph = entry;
      }
      final paragraph = entry.paragraph;
      canvas.drawParagraph(
        paragraph,
        Offset(origin.dx + run.startCol * width, origin.dy + baseline - paragraph.alphabeticBaseline),
      );
    }
    final boxGlyphs = row.boxGlyphs;
    for (var i = 0; i < boxGlyphs.length; i++) {
      final g = boxGlyphs[i];
      _glyphs.add(
        g.glyph,
        g.fg,
        Rect.fromLTWH(origin.dx + g.startCol * width, origin.dy, width, height),
        _dpr,
        count: g.cellCount,
      );
    }
  }

  void _paintLine(Canvas canvas, Offset origin, BufferLine line, int cols, double baseline) {
    final count = math.min(line.length, cols);
    var cached = _rowCache[line];
    if (cached == null || !cached.matches(line, count, cols)) {
      final isNew = cached == null;
      cached = _compileRow(line, count, cols);
      if (isNew && _rowCache.length >= _maxCachedRows) {
        _rowCache.remove(_rowCache.keys.first);
      }
      _rowCache[line] = cached;
    }
    _paintCompiledRow(canvas, origin, cached, baseline);
  }

  /// 畫面裡要自己畫的框線與方塊（每次畫完就清空，重複用）。
  final _glyphs = BoxGlyphs();

  void _paintCursor(Canvas canvas, Offset offset, double pixels) {
    final term = _terminal.terminal;
    final composing = _composing;
    final buffer = term.buffer;
    final cursor = Offset(
      offset.dx + buffer.cursorX * _cell.width,
      _snap(offset.dy + buffer.absoluteCursorY * _cell.height - pixels),
    );
    // 組字中的字（`.composition-view`）蓋在游標處：沿用終端底色與字色配細邊，淺色終端不再出現純黑塊。
    if (composing != null && composing.isNotEmpty) {
      final paragraph = _paragraph(composing, _CellLook(_palette.foreground, null, 0));
      final rect = Rect.fromLTWH(cursor.dx, cursor.dy, paragraph.maxIntrinsicWidth, _cell.height);
      canvas.drawRect(rect, Paint()..color = _palette.background);
      if (rect.width > _px && rect.height > _px) {
        canvas.drawRect(
          rect.deflate(0.5 * _px),
          Paint()
            ..color = _composingBorder
            ..style = PaintingStyle.stroke
            ..strokeWidth = _px,
        );
      }
      canvas.drawParagraph(paragraph, Offset(cursor.dx, cursor.dy + _baseline - paragraph.alphabeticBaseline));
      return;
    }
    // CLI 藏起游標時不畫；終端還沒拿到過焦點、沒按過鍵、CLI 也沒切換過全螢幕畫面時也不畫（xterm.js 的
    // isCursorInitialized：網頁端看一般的 shell 時沒有游標，App 以前沒有焦點時畫空心的一格）。
    if (!term.cursorVisibleMode || !_terminal.cursorShown) return;
    final paint = Paint()..color = _palette.cursor;
    switch (_cursor) {
      case _Cursor.bar:
        canvas.drawRect(Rect.fromLTWH(cursor.dx, cursor.dy, 1, _cell.height), paint);
      case _Cursor.off:
        break;
      case _Cursor.outline:
        canvas.drawRect(
          Rect.fromLTWH(cursor.dx + 0.5, cursor.dy + 0.5, _cell.width - 1, _cell.height - 1),
          paint
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1,
        );
    }
  }
}

/// 閱讀版（`.term-reader`）：把終端的每一列照本機的寬度重新換行；停在最下面時跟著新輸出（最快 120 毫秒畫一次）。字可以選
/// （網頁端的 user-select: text）：觸控長按選字（選取的把手與選單照 Flutter 的 iOS 樣子，選單另加「粘贴」「复制输出」，
/// 跟網格的長按選字一樣），滑鼠拖選（雙擊選詞、右鍵的「复制」、Cmd／Ctrl+C）。一列一段字，拷貝時列與列之間接上換行；
/// 選取的底色照網頁端的 `::selection`（--selection-bg）。
class _ReaderView extends StatefulWidget {
  const _ReaderView({
    super.key,
    required this.terminal,
    required this.palette,
    required this.fontSize,
    required this.clip,
    this.initialFraction,
    required this.onScroll,
    required this.onMouseDown,
    required this.onMouseUp,
    this.onPaste,
    this.onCopyOutput,
  });

  final SessionTerminal terminal;
  final TerminalPalette palette;
  final double fontSize;
  final int clip;
  final double? initialFraction;
  final ValueChanged<ScrollMetrics> onScroll;
  final PointerDownEventListener onMouseDown;
  final PointerUpEventListener onMouseUp;

  /// 觸控選字的選單另加的「粘贴」（不能輸入時 null）、「复制输出」。
  final VoidCallback? onPaste;
  final VoidCallback? onCopyOutput;

  @override
  State<_ReaderView> createState() => _ReaderViewState();
}

class _ReaderScrollController extends ScrollController {
  _ReaderScrollController({this.initialFraction});

  final double? initialFraction;

  void markBufferReplaced() {
    for (final position in positions) {
      if (position is _ReaderScrollPosition) position._bufferReplaced = true;
    }
  }

  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics, ScrollContext context, ScrollPosition? oldPosition) =>
      _ReaderScrollPosition(
        physics: physics,
        context: context,
        oldPosition: oldPosition,
        initialFraction: initialFraction,
      );
}

/// 鍵盤或終端輸出改變尺寸時，在同一次排版延續原本的停底，避免跨幀先畫在第一行再跳到底部；
/// 平台的回彈、慣性與歷史位置仍交給原有物理處理。
class _ReaderScrollPosition extends ScrollPositionWithSingleContext {
  _ReaderScrollPosition({required super.physics, required super.context, super.oldPosition, double? initialFraction})
    : _initialFraction = initialFraction,
      _stick = initialFraction != null
          ? initialFraction >= 1.0
          : (oldPosition is _ReaderScrollPosition ? oldPosition._stick : true);

  double? _initialFraction;
  bool _stick;
  var _bufferReplaced = false;

  @override
  double setPixels(double newPixels) {
    final overscroll = super.setPixels(newPixels);
    if (hasContentDimensions) _stick = pixels >= maxScrollExtent - 0.5;
    return overscroll;
  }

  @override
  void jumpTo(double value) {
    super.jumpTo(value);
    if (hasContentDimensions) _stick = pixels >= maxScrollExtent - 0.5;
  }

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    if (!hasContentDimensions) {
      double? target;
      if (_initialFraction case final fraction?) {
        _initialFraction = null;
        target = (maxScrollExtent * fraction).clamp(minScrollExtent, maxScrollExtent);
        _stick = fraction >= 1.0;
      } else if (_stick) {
        target = maxScrollExtent;
      } else if (pixels < minScrollExtent || pixels > maxScrollExtent) {
        target = pixels.clamp(minScrollExtent, maxScrollExtent);
      }
      if (target != null && (pixels - target).abs() > 0.001) {
        correctPixels(target);
        return false;
      }
    }
    final accepted = super.applyContentDimensions(minScrollExtent, maxScrollExtent);
    if (accepted) _bufferReplaced = false;
    return accepted;
  }

  @override
  bool correctForNewDimensions(ScrollMetrics oldPosition, ScrollMetrics newPosition) {
    if (_bufferReplaced) {
      _bufferReplaced = false;
      if (!_stick) {
        final distanceFromBottom = oldPosition.maxScrollExtent - oldPosition.pixels;
        final target = (newPosition.maxScrollExtent - distanceFromBottom).clamp(
          newPosition.minScrollExtent,
          newPosition.maxScrollExtent,
        );
        if ((newPosition.pixels - target).abs() > 0.001) {
          correctPixels(target);
          return false;
        }
        return true;
      }
    }
    // 停底且未處於拖動／慣性期間時，不論可視高度或內容高度變更，都在當格直接貼齊新底部並觸發視口於新位置重排。
    if (!activity!.isScrolling && (_stick || (oldPosition.maxScrollExtent - newPosition.pixels).abs() < 0.5)) {
      _stick = true;
      if ((newPosition.pixels - newPosition.maxScrollExtent).abs() > 0.001) {
        correctPixels(newPosition.maxScrollExtent);
        return false;
      }
      return true;
    }
    return super.correctForNewDimensions(oldPosition, newPosition);
  }
}

class _ReaderViewState extends State<_ReaderView> {
  late final _scroll = _ReaderScrollController(initialFraction: widget.initialFraction);

  /// 選字區的焦點：點了才拿（選字的快捷鍵），不在 Tab 的順序裡（網頁端對話區不是 Tab 停得到的地方，不然 Tab 多停一次、看不到停在哪）。
  final _selectionFocus = FocusNode(debugLabel: '阅读版选字', skipTraversal: true);
  final _cache = <BufferLine, List<ReaderRun>>{};
  Map<List<ReaderRun>, _ReaderLine> _identityLineCache = Map.identity();
  Map<_ReaderLineKey, _ReaderLine> _contentLineCache = {};
  _ReaderLine? _emptyLineCache;
  (TextStyle, Color, bool, Color)? _lineStyleKey;
  List<List<ReaderRun>> _lines = const [];
  Timer? _timer;
  Object? _buffer;

  static const _maxCachedReaderLines = 512;

  int get debugCachedLineCount => _identityLineCache.length;

  void _clearLineWidgetCaches() {
    _identityLineCache = Map.identity();
    _contentLineCache = {};
    _emptyLineCache = null;
    _lineStyleKey = null;
  }

  @override
  void initState() {
    super.initState();
    widget.terminal.addListener(_changed);
    _render();
  }

  @override
  void didUpdateWidget(_ReaderView old) {
    super.didUpdateWidget(old);
    if (old.terminal != widget.terminal) {
      old.terminal.removeListener(_changed);
      widget.terminal.addListener(_changed);
      _buffer = widget.terminal.terminal.buffer;
      _cache.clear();
      _clearLineWidgetCaches();
      _render();
      return;
    }
    if (old.clip != widget.clip || old.palette.background != widget.palette.background) {
      _cache.clear();
      _clearLineWidgetCaches();
      _render();
    }
  }

  @override
  void dispose() {
    widget.terminal.removeListener(_changed);
    _timer?.cancel();
    _selectionFocus.dispose();
    _scroll.dispose();
    _selection.dispose();
    super.dispose();
  }

  /// [_lines] 的內容，與畫面上（上一次 build）的那一份。
  _ReaderTexts _texts = _ReaderTexts(const [], const {});
  late _ReaderTexts _shown = _texts;
  late final _selection = _ReaderSelection(_shown);
  final _selectionAreaKey = GlobalKey<SelectionAreaState>();

  String get selectedText => _selection.getSelectedContent()?.plainText ?? '';

  bool get hasSelection => selectedText.isNotEmpty;

  bool get hasContent => _lines.any((line) => line.isNotEmpty);

  void selectAll() {
    _selectionFocus.requestFocus();
    _selectionAreaKey.currentState?.selectableRegion.selectAll(SelectionChangedCause.toolbar);
  }

  void _changed() {
    if (!identical(_buffer, widget.terminal.terminal.buffer)) {
      _timer?.cancel();
      _timer = null;
      if (mounted) setState(_render);
      return;
    }
    _timer ??= Timer(const Duration(milliseconds: 120), () {
      _timer = null;
      if (mounted) setState(_render);
    });
  }

  /// 上一次排的時候終端有幾欄：改過大小時主畫面重排過（列的內容就地改了），快取的每一列都不能再用。
  int? _cols;

  void _render() {
    final currentBuffer = widget.terminal.terminal.buffer;
    final replaced = _buffer != null && !identical(_buffer, currentBuffer);
    _buffer = currentBuffer;
    if (replaced) {
      _cache.clear();
      _clearLineWidgetCaches();
      _scroll.markBufferReplaced();
    } else if (_cols != widget.terminal.cols) {
      _cache.clear();
      _clearLineWidgetCaches();
    }
    _cols = widget.terminal.cols;
    _lines = readerLines(currentBuffer, widget.clip, widget.palette, cache: _cache);
    // 折行的列接回上一列（跟 readerLines 一樣）。
    var at = -1;
    _texts = _ReaderTexts(_lines, {for (final row in _cache.keys) row: row.isWrapped && at >= 0 ? at : ++at});
  }

  _ReaderLine _buildReaderLine(
    int index, {
    required TextStyle base,
    required Color selection,
    required bool widen,
    required _ReaderLine emptyLine,
  }) {
    final line = _lines[index];
    if (line.isEmpty) return emptyLine;
    var built = _identityLineCache[line];
    if (built != null) return built;
    final key = _ReaderLineKey(line);
    built = _contentLineCache[key];
    if (built == null) {
      final (:spans, :boxes) = _lineOf(line, widen: widen);
      built = _ReaderLine(spans: spans, boxes: boxes, base: base, selection: selection);
      if (_contentLineCache.length >= _maxCachedReaderLines) {
        _contentLineCache.remove(_contentLineCache.keys.first);
      }
      _contentLineCache[key] = built;
    }
    if (_identityLineCache.length >= _maxCachedReaderLines) {
      _identityLineCache.remove(_identityLineCache.keys.first);
    }
    _identityLineCache[line] = built;
    return built;
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.fontSize;
    // 跟終端的格子同一個字體（網頁端的 .term-reader 照 xterm 的 fontFamily，不看主題的 --mono）。
    final face = TapFonts.of(context).terminal;
    final base = face.style(size, height: size * 1.3, color: widget.palette.foreground);
    final selection = TapTheme.colorsOf(context).selectionBg;
    final widen = face.family == TapFaces.inconsolata.family;
    final styleKey = (base, selection, widen, widget.palette.foreground);
    if (_lineStyleKey != styleKey) {
      _clearLineWidgetCaches();
      _lineStyleKey = styleKey;
    }
    final emptyLine = _emptyLineCache ??= _ReaderLine(
      spans: const [TextSpan(text: ' ')],
      boxes: const [],
      base: base,
      selection: selection,
    );
    // 選取記在內容上，跟著這一份內容走；在換掉畫面的同一格換，免得指標照舊的畫面對到新的內容。
    if (!identical(_texts, _shown)) {
      final (texts, shown) = (_texts, _shown);
      _shown = texts;
      late final moved = texts.carried(shown);
      _selection.follow(texts, (item) => moved[item]);
    }
    // 每一列直接登記在接換行的那一層，捲動區自己不登記：捲動區裡再包一層選取時，拖選的位置算錯（選到往下兩行，偏多少跟
    // 閱讀版在畫面上的位置有關；長按選一個詞看不出來，滑鼠拖選就錯了）。
    final view = LazySelectionArea(
      delegate: _selection,
      child: CustomScrollView(
        controller: _scroll,
        scrollCacheExtent: ScrollCacheExtent.pixels(UiScale.touchOf(context) ? 1500 : 1000),
        slivers: [
          _ReaderSliverList(
            delegate: SliverChildBuilderDelegate(
              (context, index) => LazySelectionItem(
                delegate: _selection,
                index: index,
                child: _buildReaderLine(index, base: base, selection: selection, widen: widen, emptyLine: emptyLine),
              ),
              childCount: _lines.length,
              addAutomaticKeepAlives: false,
              addRepaintBoundaries: false,
              addSemanticIndexes: false,
            ),
          ),
        ],
      ),
    );
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification.depth == 0) widget.onScroll(notification.metrics);
        return false;
      },
      child: _TerminalScrollbar(
        controller: _scroll,
        child: Listener(
          onPointerDown: widget.onMouseDown,
          onPointerUp: widget.onMouseUp,
          child: SelectionArea(
            key: _selectionAreaKey,
            focusNode: _selectionFocus,
            contextMenuBuilder: _contextMenu,
            child: view,
          ),
        ),
      ),
    );
  }

  /// 選字的選單：照預設（复制、全选…），觸控時另加「粘贴」「复制输出」（跟網格的長按選字同一套）。iOS 的選單一頁放不下時
  /// 分頁：「粘贴」接在「复制」後面、「复制输出」接在「全选」後面，系統的查询、共享這類排在最後。
  Widget _contextMenu(BuildContext context, SelectableRegionState state) {
    if (!UiScale.touchOf(context)) return const SizedBox.shrink();
    final paste = widget.onPaste;
    final output = widget.onCopyOutput;
    final pasteItem = paste == null
        ? null
        : ContextMenuButtonItem(
            type: ContextMenuButtonType.paste,
            onPressed: () {
              state.hideToolbar();
              paste();
            },
          );
    final outputItem = output == null
        ? null
        : ContextMenuButtonItem(
            label: '复制输出',
            onPressed: () {
              state.hideToolbar();
              output();
            },
          );
    final items = <ContextMenuButtonItem>[];
    for (final item in state.contextMenuButtonItems) {
      items.add(item);
      if (item.type == ContextMenuButtonType.copy && pasteItem != null) items.add(pasteItem);
      if (item.type == ContextMenuButtonType.selectAll && outputItem != null) items.add(outputItem);
    }
    // 沒有「复制」「全选」可以接（全部選了沒有「全选」）時接在最後。
    if (pasteItem != null && !items.contains(pasteItem)) items.add(pasteItem);
    if (outputItem != null && !items.contains(outputItem)) items.add(outputItem);
    return AdaptiveTextSelectionToolbar.buttonItems(anchors: state.contextMenuAnchors, buttonItems: items);
  }

  /// 一列排成的幾段字與其中的框線、方塊（[_ReaderParagraph] 自己畫）：網頁端打包的 Inconsolata（fontsource 的子集）沒有
  /// 框線與方塊，閱讀版裡這些字照後備的系統等寬字排（SF Mono、Menlo、DejaVu Sans Mono 都是 0.6 個字寬，12px 時量到 7.2），
  /// 60 個「─」的分隔線在手機上排成一整行加一小段。App 打包的 Inconsolata 有這些字（0.5 個字寬）：[widen] 時照網頁端的
  /// 寬度排，寬度軸拉到 125（0.6 個字寬）。這些字本身畫成透明（排版、選字、拷貝照舊），線照終端一樣自己畫。
  ({List<InlineSpan> spans, List<_BoxRun> boxes}) _lineOf(List<ReaderRun> line, {required bool widen}) {
    final spans = <InlineSpan>[];
    final boxes = <_BoxRun>[];
    var offset = 0;
    for (final run in line) {
      final style = _style(run);
      final hidden = style
          .copyWith(color: const Color(0x00000000))
          .merge(
            widen
                ? TextStyle(
                    fontVariations: [FontVariation('wght', run.bold ? 700 : 400), const FontVariation('wdth', 125)],
                  )
                : null,
          );
      final text = StringBuffer();
      bool? box;
      void flush() {
        if (box == null || text.isEmpty) return;
        final chars = text.toString();
        if (box) boxes.add((start: offset, chars: chars, color: style.color!));
        spans.add(TextSpan(text: chars, style: box ? hidden : style));
        offset += chars.length;
        text.clear();
      }

      for (final rune in run.text.runes) {
        final next = isBoxGlyph(rune);
        if (box != null && next != box) flush();
        box = next;
        text.writeCharCode(rune);
      }
      flush();
    }
    return (spans: spans, boxes: boxes);
  }

  /// 一段字的樣式（網頁端 lineHtml 寫的 style）：淡色是整段 0.6 的透明度；底線與刪除線都有時刪除線蓋掉底線。
  TextStyle _style(ReaderRun run) {
    double alpha(Color color) => run.dim ? color.a * 0.6 : color.a;
    final color = run.color ?? widget.palette.foreground;
    return TextStyle(
      color: color.withValues(alpha: alpha(color)),
      backgroundColor: run.background?.withValues(alpha: alpha(run.background!)),
      fontWeight: run.bold ? FontWeight.w700 : null,
      fontVariations: run.bold ? const [FontVariation('wght', 700)] : null,
      fontStyle: run.italic ? FontStyle.italic : null,
      decoration: run.strike
          ? TextDecoration.lineThrough
          : run.underline
          ? TextDecoration.underline
          : null,
      decorationColor: color,
    );
  }
}

class _ReaderSliverList extends SliverList {
  const _ReaderSliverList({required super.delegate});

  @override
  SliverMultiBoxAdaptorElement createElement() => _ReaderSliverElement(this);
}

class _ReaderSliverElement extends SliverMultiBoxAdaptorElement {
  _ReaderSliverElement(super.widget);

  @override
  void debugVisitOnstageChildren(ElementVisitor visitor) => visitChildren(visitor);
}

/// 閱讀版一列裡的一段框線或方塊：在這一列的字裡從第幾個字起、是哪幾個字、什麼顏色。
typedef _BoxRun = ({int start, String chars, Color color});

class _ReaderLineKey {
  _ReaderLineKey(this.runs) : _hash = Object.hashAll(runs);

  final List<ReaderRun> runs;
  final int _hash;

  @override
  int get hashCode => _hash;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is _ReaderLineKey && _hash == other._hash && listEquals(runs, other.runs));
}

/// 閱讀版的一列（[Text.rich] 的做法，換成會自己畫框線的 [_ReaderText]）。
class _ReaderLine extends StatelessWidget {
  const _ReaderLine({required this.spans, required this.boxes, required this.base, required this.selection});

  final List<InlineSpan> spans;
  final List<_BoxRun> boxes;
  final TextStyle base;
  final Color selection;

  @override
  Widget build(BuildContext context) {
    final defaults = DefaultTextStyle.of(context);
    return _ReaderText(
      text: TextSpan(style: defaults.style.merge(base), children: spans),
      boxes: boxes,
      textScaler: MediaQuery.textScalerOf(context),
      textHeightBehavior: defaults.textHeightBehavior ?? DefaultTextHeightBehavior.maybeOf(context),
      selectionRegistrar: SelectionContainer.maybeOf(context),
      selectionColor: selection,
    );
  }
}

/// 閱讀版一列的字：框線與方塊的字是透明的，畫完字之後照終端一樣自己畫（ui/box_glyphs.dart：1 個 CSS 像素的實線、對齊
/// 裝置像素）。照字型畫時 Inconsolata 的「─」比一格寬、跟隔壁重疊，抗鋸齒疊出一亮一暗的接縫，看起來像虛線；網頁端的閱讀版
/// 是後備的系統等寬字，細的實線。
class _ReaderText extends RichText {
  _ReaderText({
    required super.text,
    required this.boxes,
    super.textScaler,
    super.textHeightBehavior,
    super.selectionRegistrar,
    super.selectionColor,
  });

  final List<_BoxRun> boxes;

  @override
  RenderParagraph createRenderObject(BuildContext context) => _ReaderParagraph(
    text,
    boxes: boxes,
    textDirection: textDirection ?? Directionality.of(context),
    textScaler: textScaler,
    textHeightBehavior: textHeightBehavior,
    locale: locale ?? Localizations.maybeLocaleOf(context),
    registrar: selectionRegistrar,
    selectionColor: selectionColor,
    devicePixelRatio: MediaQuery.maybeDevicePixelRatioOf(context) ?? View.maybeOf(context)?.devicePixelRatio ?? 1,
  );

  @override
  void updateRenderObject(BuildContext context, RenderParagraph renderObject) {
    super.updateRenderObject(context, renderObject);
    (renderObject as _ReaderParagraph).boxes = boxes;
  }
}

class _ReaderParagraph extends RenderParagraph {
  _ReaderParagraph(
    super.text, {
    required this._boxes,
    required super.textDirection,
    super.textScaler,
    super.textHeightBehavior,
    super.locale,
    super.registrar,
    super.selectionColor,
    super.devicePixelRatio,
  });

  List<_BoxRun> _boxes;
  set boxes(List<_BoxRun> value) {
    if (listEquals(value, _boxes)) return;
    _boxes = value;
    _cells = null;
    markNeedsPaint();
  }

  /// 每一個框線、方塊字元排在哪一格（排版變了重算）。
  List<(int, Color, Rect)>? _cells;
  final _glyphs = BoxGlyphs();

  @override
  void performLayout() {
    super.performLayout();
    _cells = null;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    if (_boxes.isEmpty) return;
    final cells = _cells ??= [
      for (final run in _boxes)
        for (var index = 0; index < run.chars.length; index++)
          if (getBoxesForSelection(TextSelection(baseOffset: run.start + index, extentOffset: run.start + index + 1))
              case [final box, ...])
            (run.chars.codeUnitAt(index), run.color, box.toRect()),
    ];
    for (final (code, color, cell) in cells) {
      _glyphs.add(code, color, cell.shift(offset), devicePixelRatio);
    }
    if (!_glyphs.isEmpty) _glyphs.paint(context.canvas);
  }
}

/// 閱讀版的內容，給選取用：捲出畫面、沒有建出來的列也知道是什麼字。[_rows] 是終端的每一列（由上到下）接在閱讀版的第幾列。
class _ReaderTexts implements LazySelectionText {
  _ReaderTexts(this._lines, this._rows);

  final List<List<ReaderRun>> _lines;
  final Map<BufferLine, int> _rows;
  late final _plain = List<String?>.filled(_lines.length, null);

  String plain(int index) => _plain[index] ??= [for (final run in _lines[index]) run.text].join();

  @override
  int get length => _lines.length;

  /// 空的一列在畫面上是一個空白。
  @override
  List<String> textsAt(int index) => [_lines[index].isEmpty ? ' ' : plain(index)];

  @override
  Object idAt(int index) => index;

  /// [old] 的每一列現在是第幾列，不在了是 null。先認終端的同一列：字沒變、後面又接了字，或最前面那一列的前半截被移除。其餘的
  /// （CLI 就地重畫、整份換過）照內容依序對齊，對不到的就是原來的字已經不在。
  List<int?> carried(_ReaderTexts old) {
    final moved = List<int?>.filled(old.length, null);
    var (from, to, last) = (0, 0, -1);
    for (final MapEntry(key: row, value: at) in _rows.entries) {
      if (at == last) continue;
      last = at;
      if (at >= length) break;
      final was = old._rows[row];
      if (was == null || was < from || was >= old.length) continue;
      final (before, now) = (old.plain(was), plain(at));
      // 空的列到處都是，只靠前後的內容認。
      if (before.isEmpty || now.isEmpty) continue;
      if (!now.startsWith(before) && (at > 0 || !before.endsWith(now))) continue;
      _align(old, moved, from, was, to, at);
      moved[was] = at;
      (from, to) = (was + 1, at + 1);
    }
    _align(old, moved, from, old.length, to, length);
    return moved;
  }

  /// [old] 的 [from]..[until] 與這一份的 [to]..[end]：找出順序一致、對得上最多字的一組，記進 [moved]。
  void _align(_ReaderTexts old, List<int?> moved, int from, int until, int to, int end) {
    while (from < until && to < end && old.plain(from) == plain(to)) {
      moved[from++] = to++;
    }
    while (from < until && to < end && old.plain(until - 1) == plain(end - 1)) {
      moved[--until] = --end;
    }
    final (rows, columns) = (until - from, end - to);
    if (rows == 0 || columns == 0) return;
    final ids = <String, int>{};
    int id(String text) => text.isEmpty ? 0 : ids.putIfAbsent(text, () => ids.length + 1);
    final before = [for (var row = from; row < until; row++) id(old.plain(row))];
    final now = [for (var column = to; column < end; column++) id(plain(column))];
    // best[row][column]：從這裡往後最多對上多少，有字的一列比空的重要。
    final best = [for (var row = 0; row <= rows; row++) Int32List(columns + 1)];
    int worth(int row, int column) => best[row + 1][column + 1] + (before[row] == 0 ? 1 : 8);
    for (var row = rows - 1; row >= 0; row--) {
      for (var column = columns - 1; column >= 0; column--) {
        best[row][column] = before[row] == now[column]
            ? worth(row, column)
            : math.max(best[row + 1][column], best[row][column + 1]);
      }
    }
    for (var (row, column) = (0, 0); row < rows && column < columns;) {
      if (before[row] == now[column] && best[row][column] == worth(row, column)) {
        moved[from + row++] = to + column++;
      } else if (best[row][column] == best[row + 1][column]) {
        row++;
      } else {
        column++;
      }
    }
  }
}

/// 閱讀版選取的字：一列一段，拷貝時列與列之間接上換行（空的一列畫成一個空白，拷貝時是空行）。
class _ReaderSelection extends LazySelectionDelegate {
  _ReaderSelection(super.texts);

  @override
  SelectedContent? getSelectedContent() {
    final content = super.getSelectedContent();
    return content == null
        ? null
        : SelectedContent(plainText: content.plainText.split('\n').map(readerCopyLine).join('\n'));
  }
}

/// 閱讀版的說明（`.reader-note`）：上方置中的一條小提示，停約 4 秒後淡出（6 秒的動畫，前七成不動）。
class _ReaderNote extends StatefulWidget {
  const _ReaderNote({required this.cols});

  final int cols;

  @override
  State<_ReaderNote> createState() => _ReaderNoteState();
}

class _ReaderNoteState extends State<_ReaderNote> with SingleTickerProviderStateMixin {
  late final _fade = AnimationController(vsync: this, duration: const Duration(seconds: 6))..forward();

  @override
  void dispose() {
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return IgnorePointer(
      child: FadeTransition(
        opacity: _fade.drive(
          TweenSequence([
            TweenSequenceItem(tween: ConstantTween(1.0), weight: 70),
            TweenSequenceItem(tween: Tween(begin: 1.0, end: 0.0).chain(CurveTween(curve: tapEase)), weight: 30),
          ]),
        ),
        child: Semantics(
          liveRegion: true,
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 3 * px),
            decoration: BoxDecoration(
              color: c.panelBg.withValues(alpha: 0.92),
              border: Border.all(color: c.border, width: px),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
            ),
            child: Text(
              '电脑正在用 ${widget.cols} 列全宽终端，这里按本机宽度重新换行显示',
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(10.6786, height: 16, color: c.fg2),
            ),
          ),
        ),
      ),
    );
  }
}

/// 縮放時的字號、「已复制」（`.pinch-badge`）：跟隨主題面板底色的膠囊。
class _Badge extends StatelessWidget {
  const _Badge({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return IgnorePointer(
      child: ExcludeSemantics(
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 2 * px),
          decoration: BoxDecoration(
            color: c.panelBg.withValues(alpha: 0.92),
            border: Border.all(color: c.border, width: px),
            borderRadius: BorderRadius.circular(TapSizes.radiusPill),
          ),
          child: Text(text, style: TapText.mono(11.1429, color: c.fg2)),
        ),
      ),
    );
  }
}

/// 非直接鍵入態輕點終端時浮出的可點提示膠囊。
class _DirectHintPill extends StatelessWidget {
  const _DirectHintPill({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Semantics(
      container: true,
      button: true,
      liveRegion: true,
      label: '点击开启直接键入',
      excludeSemantics: true,
      onTap: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: BoxConstraints(minHeight: 32 * px),
          padding: EdgeInsets.symmetric(horizontal: 12 * px, vertical: 6 * px),
          decoration: BoxDecoration(
            color: c.panelBg.withValues(alpha: 0.94),
            border: Border.all(color: c.brand.withValues(alpha: 0.45), width: px),
            borderRadius: BorderRadius.circular(TapSizes.radiusPill),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6 * px,
            children: [
              TapIconView(TapIcon.keyboard, size: 14 * px, color: c.brand),
              Text(
                '点击开启直接键入',
                style: TapText.sans(11.6, weight: FontWeight.w500, color: c.fg),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 捲至頂端附近時浮出的按需載入膠囊：觸發補齊更早的完整終端記錄（L2）。
class _LoadOlderPill extends StatelessWidget {
  const _LoadOlderPill({required this.loading, required this.onTap});

  final bool loading;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final label = loading ? '正在加载…' : '加载更早终端记录';
    return FocusTap(
      onTap: loading ? null : onTap,
      radius: TapSizes.radiusPill,
      unit: px,
      child: Semantics(
        container: true,
        button: true,
        enabled: !loading,
        label: label,
        excludeSemantics: true,
        onTap: loading ? null : onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: loading ? null : onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: 28 * px),
            padding: EdgeInsets.symmetric(horizontal: 11 * px, vertical: 5 * px),
            decoration: BoxDecoration(
              color: c.panelBg.withValues(alpha: 0.92),
              border: Border.all(color: c.border, width: px),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 5 * px,
              children: [
                TapIconView(
                  loading ? TapIcon.clock : TapIcon.history,
                  size: 13 * px,
                  color: loading ? c.mutedFg : c.fg2,
                ),
                Text(
                  label,
                  style: TapText.sans(11.1429, weight: FontWeight.w500, color: loading ? c.mutedFg : c.fg2),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 回到最新输出（`.jump-button`）：34 見方的圓鈕、向下的箭頭；捲上去之後有新輸出時右上角一個品牌色的點。
class _JumpButton extends StatelessWidget {
  const _JumpButton({required this.shown, required this.unread, required this.onTap});

  final bool shown;
  final bool unread;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final shadows = TapTheme.of(context).shadows;
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return IgnorePointer(
      ignoring: !shown,
      child: AnimatedOpacity(
        duration: TapMotion.normal,
        curve: tapEase,
        opacity: shown ? 1 : 0,
        child: AnimatedSlide(
          duration: TapMotion.normal,
          curve: tapEase,
          offset: shown ? Offset.zero : const Offset(0, 6 / 34),
          child: FocusTap(
            onTap: shown ? onTap : null,
            radius: 17 * px,
            unit: px,
            child: Semantics(
              container: true,
              button: true,
              label: unread ? '回到最新输出（有新输出）' : '回到最新输出',
              excludeSemantics: true,
              onTap: onTap,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onTap,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    // 主題的掛勾樣式（`[data-part="jump-button"]`）：底、框、圓角、陰影、毛玻璃、箭頭的顏色。
                    ThemePart(
                      part: 'jump-button',
                      builder: (context, part) {
                        final border = Border.all(color: c.border, width: px);
                        final surface = PartSurface(
                          part,
                          color: c.panelBg,
                          border: border,
                          shape: BoxShape.circle,
                          shadows: scaledShadows(shadows.shadowFloat, px),
                          inset: scaledShadows(shadows.floatInset, px),
                          current: c.fg2,
                          box: Size.square(34 * px),
                          scale: px,
                        );
                        return partBackdrop(
                          part,
                          radius: surface.radius ?? BorderRadius.circular(17 * px),
                          child: Container(
                            width: 34 * px,
                            height: 34 * px,
                            decoration: part.isEmpty
                                ? BoxDecoration(
                                    color: c.panelBg,
                                    shape: BoxShape.circle,
                                    border: border,
                                    boxShadow: scaledShadows(shadows.shadowFloat, px),
                                  ).withInset(scaledShadows(shadows.floatInset, px))
                                : surface.decoration(context),
                            alignment: Alignment.center,
                            child: TapIconView(
                              TapIcon.arrowDown,
                              size: 17 * px,
                              color: part.textColor(inherited: c.fg2) ?? c.fg2,
                            ),
                          ),
                        );
                      },
                    ),
                    if (unread)
                      Positioned(
                        top: -2 * px,
                        right: -2 * px,
                        child: Container(
                          width: 9 * px,
                          height: 9 * px,
                          decoration: BoxDecoration(
                            color: c.brandFill,
                            shape: BoxShape.circle,
                            boxShadow: [BoxShadow(color: c.panelBg, spreadRadius: 2 * px)],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 直接鍵入的鍵盤（xterm.js 藏起來的 textarea）：焦點在終端時接上系統的輸入法，打的字照原樣送進終端。
/// - 送出鍵是「发送」（網頁端 `enterkeyhint="send"`），按下送回車。
/// - 組字中（中文輸入法的拼音）不送，選好字才送出那幾個字；組字中的字畫在游標處。
/// - 一次換上好幾個字、又含換行（鍵盤的「粘贴」）時當成貼上：CLI 開啟括號粘貼時包起來，跟 ⌘V 一樣。
/// - 輸入框裡一直放著兩個看不見的字（零寬空白）：退格刪掉它們時才知道按了退格（空的輸入框按退格系統不會告訴 App），
///   每次都放回去。
/// - 收輸入法的 delta（一次一個改動，帶著改之前的字），不收整個值：送出後清回的通知尚未到達平台時，打得快也不會把
///   已送出的字再送一次（logic/terminal_typing.dart 算每一次刪除與輸入的字）。
/// - 實體鍵盤：方向鍵、Home、End、PgUp、PgDn、Delete、Esc、Tab、回車、退格照 xterm 的序列；Ctrl+字母是控制字元；
///   ⌘V、Ctrl+Shift+V 貼上（CLI 開了括號貼上時包起來）。
class _TerminalInput extends StatefulWidget {
  const _TerminalInput({
    required this.focusNode,
    required this.enabled,
    required this.terminal,
    required this.onInput,
    required this.onComposing,
    required this.onCopySelection,
    required this.onPaste,
    required this.hasSelection,
    required this.reader,
    required this.caret,
    required this.child,
  });

  final FocusNode focusNode;
  final bool enabled;
  final SessionTerminal terminal;
  final void Function(String data, {bool typed}) onInput;
  final ValueChanged<String?> onComposing;
  final Future<void> Function() onCopySelection;
  final Future<void> Function() onPaste;
  final bool Function() hasSelection;
  final bool reader;
  final ({Matrix4 transform, Rect rect, Size size})? Function() caret;
  final Widget child;

  /// 鍵盤收起之後再叫出來（焦點還在終端）。
  static void show(FocusNode node) {
    if (!node.hasFocus) {
      node.requestFocus();
      return;
    }
    for (final state in _live) {
      if (state.widget.focusNode == node) state._open();
    }
  }

  static final _live = <_TerminalInputState>{};

  @override
  State<_TerminalInput> createState() => _TerminalInputState();
}

/// 輸入框平常的值：只有兩個看不見的字（logic/terminal_typing.dart 的 [typingPlaceholder]），游標在最後。
const _resting = TextEditingValue(text: typingPlaceholder, selection: TextSelection.collapsed(offset: 2));

class _TerminalInputState extends State<_TerminalInput> with TextInputClient, DeltaTextInputClient {
  TextInputConnection? _connection;
  var _value = _resting;
  int? _viewId;
  var _caretScheduled = false;

  @override
  void initState() {
    super.initState();
    _TerminalInput._live.add(this);
    widget.focusNode.addListener(_focusChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final connection = _connection;
    if (connection != null && connection.attached) {
      final viewId = View.maybeOf(context)?.viewId;
      if (viewId != _viewId) {
        connection.updateConfig(_inputConfig(viewId: viewId));
      }
    }
  }

  @override
  void didUpdateWidget(_TerminalInput old) {
    super.didUpdateWidget(old);
    if (old.focusNode != widget.focusNode) {
      old.focusNode.removeListener(_focusChanged);
      widget.focusNode.addListener(_focusChanged);
    }
    if (!widget.enabled) {
      _close();
    } else if (!old.enabled && widget.focusNode.hasFocus) {
      _open();
      // 「直接键入」在同一次點擊裡切換、要焦點：焦點的通知比 enabled 早到（那時 [_focusChanged] 不算），這裡才算拿到
      // 焦點，之後畫游標（xterm.js 的輸入框一拿到焦點就 _showCursor）。通知監聽者要等這一格建完。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.enabled && widget.focusNode.hasFocus) widget.terminal.showCursor();
      });
    }
  }

  @override
  void dispose() {
    _TerminalInput._live.remove(this);
    widget.focusNode.removeListener(_focusChanged);
    _close();
    super.dispose();
  }

  void _focusChanged() {
    if (widget.focusNode.hasFocus && widget.enabled) {
      // 終端拿到焦點：之後畫游標（xterm.js 在輸入框拿到焦點時的 _showCursor）。
      widget.terminal.showCursor();
      _open();
    } else if (!widget.focusNode.hasFocus) {
      _close();
    }
  }

  TextInputConfiguration _inputConfig({int? viewId}) {
    final dark = TapTheme.of(context).dark;
    // Windows 引擎（TextInputPlugin::SetClient）必須有整數 viewId，缺省為 null 時會拒絕建立輸入連線、所有字元與輸入法都進不來。
    _viewId = viewId ?? View.maybeOf(context)?.viewId;
    return TextInputConfiguration(
      viewId: _viewId,
      inputType: TextInputType.text,
      inputAction: TextInputAction.send,
      keyboardAppearance: dark ? Brightness.dark : Brightness.light,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      smartDashesType: SmartDashesType.disabled,
      smartQuotesType: SmartQuotesType.disabled,
      textCapitalization: TextCapitalization.none,
      // 照輸入法的一次次改動算送出的字，不照整個值（見 [updateEditingValueWithDeltas]）。
      enableDeltaModel: true,
    );
  }

  void _open() {
    if (!widget.enabled) return;
    final connection = _connection;
    if (connection != null && connection.attached) {
      connection.show();
      _placeCaretLater();
      return;
    }
    _value = _resting;
    _connection = TextInput.attach(this, _inputConfig())
      ..setEditingState(_value)
      ..show();
    _placeCaret();
    _placeCaretLater();
  }

  void _close() {
    final connection = _connection;
    _connection = null;
    if (connection != null && connection.attached) connection.close();
    widget.onComposing(null);
  }

  /// 告訴輸入法游標在哪（候選框、組字的位置照它放）。
  void _placeCaret() {
    final connection = _connection;
    final caret = widget.caret();
    if (connection == null || !connection.attached || caret == null) return;
    connection
      ..setEditableSizeAndTransform(caret.size, caret.transform)
      ..setCaretRect(caret.rect)
      ..setComposingRect(caret.rect);
  }

  void _placeCaretLater() {
    if (_caretScheduled || _connection == null) return;
    _caretScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _caretScheduled = false;
      if (!mounted) return;
      _placeCaret();
    });
  }

  void _send(String data, {bool typed = false}) {
    if (data.isEmpty) return;
    // 送出按鍵：之後畫游標（xterm.js 處理按鍵時的 _showCursor）。
    widget.terminal.showCursor();
    widget.onInput(data, typed: typed);
  }

  @override
  TextEditingValue? get currentTextEditingValue => _value;

  @override
  AutofillScope? get currentAutofillScope => null;

  /// 輸入法送來一批改動（delta）。每一筆都帶著輸入法改之前的字（oldText），照它算這一次刪除與輸入的字，不照這邊
  /// 以為輸入框裡有什麼：這邊清回 [_resting] 的通知要等平台收到才生效，打得快時（idb 的 `text`、實體鍵盤連打）輸入法
  /// 接著在尚未清除的字後面打。以前收的是整個值（「e」「ec」「ech」「echo」），跟清空之後的值比，舊的字被當成新打的，
  /// 終端裡出現「eecechecho」。delta 只帶改之後的組字範圍：改之前的字跟這邊記的相同時沿用這邊記的組字範圍，不同時
  /// （清空已生效、這邊尚未記下）就是沒有組字（只在沒有組字時清回）。
  @override
  void updateEditingValueWithDeltas(List<TextEditingDelta> deltas) {
    for (final delta in deltas) {
      final before = TextEditingValue(
        text: delta.oldText,
        composing: delta.oldText == _value.text ? _value.composing : TextRange.empty,
      );
      _take(before, delta.apply(before));
    }
    _settle();
  }

  /// 整個值的通知（不送 delta 的平台、元件測試）：只能跟這邊記的值比。
  @override
  void updateEditingValue(TextEditingValue value) {
    _take(_value, value);
    _settle();
  }

  /// 輸入法的一次改動：刪掉幾個字就送幾個 DEL，打的字照原樣送出，貼上的多行字照 pasteData 送
  /// （logic/terminal_typing.dart）。
  void _take(TextEditingValue before, TextEditingValue after) {
    _value = after;
    final edit = typedEdit(before, after, bracketed: widget.terminal.terminal.bracketedPasteMode);
    for (var index = 0; index < edit.deletes; index++) {
      _send('\x7f');
    }
    _send(edit.text, typed: true);
  }

  /// 一批改動處理完：組字中時把組字的字畫在游標處；沒有組字、輸入框裡不只有看不見的字時清回 [_resting]，之後的退格才
  /// 刪得到看不見的字。
  void _settle() {
    final composing = composingText(_value);
    widget.onComposing(composing);
    if (composing != null) {
      _placeCaret();
      return;
    }
    _placeCaretLater();
    if (_value.text == typingPlaceholder) return;
    _value = _resting;
    _connection?.setEditingState(_resting);
  }

  @override
  void performAction(TextInputAction action) => _send('\r');

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void connectionClosed() {
    _connection = null;
    widget.onComposing(null);
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void insertTextPlaceholder(Size size) {}

  @override
  void removeTextPlaceholder() {}

  @override
  void showToolbar() {}

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyUpEvent &&
        widget.hasSelection() &&
        event.logicalKey == LogicalKeyboardKey.keyC &&
        (HardwareKeyboard.instance.isMetaPressed || HardwareKeyboard.instance.isControlPressed)) {
      unawaited(widget.onCopySelection());
      return KeyEventResult.handled;
    }
    if (!widget.enabled || event is KeyUpEvent || !_value.composing.isCollapsed) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final key = event.logicalKey;
    // 閱讀版裡滑鼠拖選了字（焦點在裡面選字的那一層，終端還算有焦點，打的字照樣送進終端）：Mac 以外的 Ctrl+C、
    // Ctrl+Shift+C 交給選字的那一層拷貝選到的字，不送出 ^C（網頁端選了字之後焦點不在終端，Ctrl+C 是瀏覽器的拷貝）。Mac 的
    // ⌘C 本來就不送進終端，Ctrl+C 照舊是 ^C。
    final apple = defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;
    if (widget.reader &&
        !apple &&
        key == LogicalKeyboardKey.keyC &&
        keyboard.isControlPressed &&
        !keyboard.isAltPressed &&
        !widget.focusNode.hasPrimaryFocus) {
      return KeyEventResult.ignored;
    }
    // 貼上：⌘V（Mac、iPad）、Ctrl+Shift+V（Ctrl+V 留給終端的 ^V）。
    if (key == LogicalKeyboardKey.keyV &&
        (keyboard.isMetaPressed || (keyboard.isControlPressed && keyboard.isShiftPressed))) {
      unawaited(widget.onPaste());
      return KeyEventResult.handled;
    }
    final data = hardwareKey(
      key,
      ctrl: keyboard.isControlPressed,
      alt: keyboard.isAltPressed,
      shift: keyboard.isShiftPressed,
      applicationCursor: widget.terminal.applicationCursor,
    );
    if (data == null) return KeyEventResult.ignored;
    _send(data);
    return KeyEventResult.handled;
  }

  /// 能直接鍵入時是一個輸入框（xterm.js 藏起來的 textarea，名稱「原生终端输入」）：VoiceOver 找得到；網頁版打開語意層時，
  /// 瀏覽器的輸入框也照它建。
  @override
  Widget build(BuildContext context) => Focus(
    focusNode: widget.focusNode,
    onKeyEvent: _key,
    // 焦點的語意由下面的輸入框自己寫（Focus 寫的會併進外層「原生 CLI 会话输出」，網頁版的焦點跑到那一層去）。
    includeSemantics: false,
    child: Semantics(
      container: true,
      textField: widget.enabled,
      focusable: widget.enabled,
      focused: widget.enabled && widget.focusNode.hasFocus,
      label: widget.enabled ? '原生终端输入' : null,
      onTap: widget.enabled ? () => _TerminalInput.show(widget.focusNode) : null,
      child: widget.child,
    ),
  );
}

/// 實體鍵盤的一個鍵要送的序列（xterm.js 的 keyboard 編碼）；不是終端的按鍵（一般的字交給輸入法）時是 null。
String? hardwareKey(
  LogicalKeyboardKey key, {
  bool ctrl = false,
  bool alt = false,
  bool shift = false,
  bool applicationCursor = false,
}) {
  final modifier = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0);
  String cursor(String final_) =>
      modifier > 1 ? '\x1b[1;$modifier$final_' : (applicationCursor ? '\x1bO$final_' : '\x1b[$final_');
  String tilde(int code) => modifier > 1 ? '\x1b[$code;$modifier~' : '\x1b[$code~';
  final meta = alt ? '\x1b' : '';
  if (key == LogicalKeyboardKey.arrowUp) return cursor('A');
  if (key == LogicalKeyboardKey.arrowDown) return cursor('B');
  if (key == LogicalKeyboardKey.arrowRight) return cursor('C');
  if (key == LogicalKeyboardKey.arrowLeft) return cursor('D');
  if (key == LogicalKeyboardKey.home) return cursor('H');
  if (key == LogicalKeyboardKey.end) return cursor('F');
  if (key == LogicalKeyboardKey.pageUp) return tilde(5);
  if (key == LogicalKeyboardKey.pageDown) return tilde(6);
  if (key == LogicalKeyboardKey.delete) return tilde(3);
  if (key == LogicalKeyboardKey.insert) return tilde(2);
  if (key == LogicalKeyboardKey.escape) return '\x1b';
  if (key == LogicalKeyboardKey.tab) return shift ? '\x1b[Z' : '$meta\t';
  if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) return '$meta\r';
  if (key == LogicalKeyboardKey.backspace) return ctrl ? '\x08' : '$meta\x7f';
  final label = key.keyLabel;
  if (ctrl && !alt && label.length == 1) {
    final code = label.toLowerCase().codeUnitAt(0);
    if (code >= 0x61 && code <= 0x7a) return String.fromCharCode(code - 0x60);
  }
  return null;
}

class _ClipboardMenuError implements Exception {
  const _ClipboardMenuError(this.message);

  final String message;

  @override
  String toString() => message;
}
