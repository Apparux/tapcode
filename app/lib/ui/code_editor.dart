// 程式碼編輯器：設定檔原文（pages/config_editor.dart）與右側欄文件的「编辑」用。對應網頁端 web/src/FileEditor.tsx 的
// CodeMirror 6（basicSetup、lineWrapping、indentWithTab、look 的配色）：行號、上色（「代码高亮」插件的規則與配色，跟對話
// 裡的程式碼同一套）、目前那一行、配對的括號、相同的字、搜尋與取代（⌘F／Ctrl+F）、自動補上括號、換行照縮排、Tab 縮排、
// 復原與重做、⌘S 存檔。畫面在 code_editor_view.dart，編輯規則在 logic/code_document.dart。
//
// 為什麼自己畫：一般的多行輸入框整份是一段字，打一個字整份重排，上了色的幾千段字在
// flutter_tester 裡三千行要 6 秒（沒上色 60 毫秒）；re_editor 0.10.0 的相依（isolate_manager 4 → web 0.5）跟 App 的
// web ^1.1.1 衝突、網頁版編不過，觸控的長按是選字（不是 iOS 的放大鏡移游標）、捲動沒有回彈、沒有無障礙語意。這裡每一行
// 各自排版、只排看得到的；輸入法、選字的手勢、把手與「拷贝／粘贴」選單、放大鏡照 Flutter 輸入框在 iOS 上的做法。
//
// 輸入法：只把游標所在的那幾行（選取跨到的行）交給輸入法，前面加一個看不見的字（U+200B）：在行首按退格時輸入法刪掉它，
// 才知道要接回上一行（re_editor 的做法）。收輸入法的 delta（一次一個改動，帶著改之前的字），不收整個值：
// 這邊套了規則、游標換到下一行時送回輸入法的值要等平台收到才生效，生效時也不回報，打得快時輸入法接著在
// 舊的字上打。每一筆改動照改之前的字認出輸入法當時手上的值（它上一次改動之後的值，或這邊送出、平台已套用的值），以
// 那個值的游標（組字範圍）對齊這邊的游標（組字範圍），改動照離它多遠換到文件裡，再套上 CodeMirror 的規則（換行照縮排、
// 括號補另一半、行首空白裡退格退一層）；組字中的字照原樣，每次換上輸入法給的整段組字。送出的值尚未確認生效時，最後
// 送出的一定是現在的值。拼音組字沒選字就失去焦點、或手指按在編輯器外面時，拿掉音節之間的 U+2006（跟
// ui/ime_commit.dart 對一般輸入框的處理一樣）。分不出的（平台才收到更早送出的值時）：輸入法把看不見的字刪掉之後、
// 回送的值到之前再按退格，系統不通知；平台才收到組字中的舊值、接著打的字正好是那段舊組字的開頭，跟退格分不出來。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

import '../logic/code_document.dart';
import '../logic/code_search.dart';
import '../logic/code_tokens.dart';
import '../plugins/code_highlight/highlight.dart';
import '../theme/theme.dart';
import 'code_editor_view.dart';
import 'code_search_panel.dart';
import 'context_menu.dart' show BrowserContextMenuGuard;
import 'float_portal.dart';
import 'form.dart' show cssPx;
import '../platform/text_input.dart';
import 'ui_scale.dart';

/// 編輯器的內容、選取、組字、上色與復原。
class CodeEditorController extends CodeEditorControllerBase {
  CodeEditorController({String text = ''}) : _doc = CodeText(text);

  CodeText _doc;
  var _selection = const TextSelection.collapsed(offset: 0);
  var _composing = TextRange.empty;
  var _tokens = CodeTokens.empty;
  var _revision = 0;

  /// 改行的記錄從哪一版開始（換掉整份文字時重來）。
  var _logFrom = 0;
  final _log = <({int revision, int first, int oldLast, int newLast})>[];
  final _history = CodeHistory();

  /// 自動補上、還留在原處的右括號與引號（closeBrackets：在它前面打同一個字時跳過去）。
  final _closers = <int>{};

  @override
  CodeText get doc => _doc;
  String get text => _doc.text;
  @override
  TextSelection get selection => _selection;
  @override
  TextRange get composing => _composing;
  @override
  int get revision => _revision;
  bool get isComposing => _composing.isValid && !_composing.isCollapsed;
  CodeTokens get tokens => _tokens;
  Set<int> get closers => _closers;
  bool get canUndo => _history.canUndo;
  bool get canRedo => _history.canRedo;
  String get selectedText => _selection.isValid && !_selection.isCollapsed ? _selection.textInside(text) : '';

  /// 換上整份文字（讀進來、重新載入）：游標回到開頭，復原清空。
  set text(String value) {
    _doc = CodeText(value);
    _selection = const TextSelection.collapsed(offset: 0);
    _composing = TextRange.empty;
    _tokens = CodeTokens.empty;
    _history.clear();
    _closers.clear();
    _revision++;
    _log.clear();
    _logFrom = _revision;
    notifyListeners();
  }

  /// 上色的結果（編輯器整份重算後換上）。
  set tokens(CodeTokens value) {
    _tokens = value;
    notifyListeners();
  }

  @override
  List<({int start, int end, HlKind? kind, bool italic, bool bold})> tokensWithin(int from, int to) =>
      _tokens.within(from, to);

  @override
  List<({int first, int oldLast, int newLast})>? lineChangesSince(int since) {
    if (since == _revision) return const [];
    if (since < _logFrom || _log.isEmpty || _log.first.revision > since + 1) return null;
    return [
      for (final entry in _log)
        if (entry.revision > since) (first: entry.first, oldLast: entry.oldLast, newLast: entry.newLast),
    ];
  }

  TextSelection _clamp(TextSelection selection) {
    final length = _doc.length;
    return selection.copyWith(
      baseOffset: selection.baseOffset.clamp(0, length),
      extentOffset: selection.extentOffset.clamp(0, length),
    );
  }

  /// 換選取（與組字的範圍）。
  void select(TextSelection selection, {TextRange composing = TextRange.empty}) {
    final next = _clamp(selection);
    if (next == _selection && composing == _composing) return;
    _selection = next;
    _composing = composing;
    _keepClosersOn(next);
    notifyListeners();
  }

  /// 游標移到別行：自動補上的右半不再記著（closeBrackets 的 bracketState）。
  void _keepClosersOn(TextSelection selection) {
    if (_closers.isEmpty) return;
    final line = _doc.lineOf(selection.extentOffset);
    final start = _doc.lineStart(line);
    final end = _doc.lineEnd(line);
    _closers.removeWhere((at) => at < start || at > end);
  }

  /// 把 [start]–[end] 換成 [insert]，之後選取 [selection]（沒給時游標在新字後面）。[kind] 相同、接在一起的改動在復原時
  /// 併成一步；[closer] 是這次自動補上的右半的位置。
  void replace(
    int start,
    int end,
    String insert, {
    TextSelection? selection,
    TextRange composing = TextRange.empty,
    String? kind,
    int? closer,
  }) {
    final before = _selection;
    final removed = _doc.text.substring(start, end);
    _apply(start, end, insert);
    _selection = _clamp(selection ?? TextSelection.collapsed(offset: start + insert.length));
    _composing = composing;
    if (closer != null) _closers.add(closer);
    _keepClosersOn(_selection);
    if (removed.isNotEmpty || insert.isNotEmpty) {
      _history.record(
        CodeChange(start: start, removed: removed, inserted: insert, before: before, after: _selection),
        kind: kind,
        at: clock.now(),
      );
    }
    notifyListeners();
  }

  /// 套用一段算好的改動（編輯規則傳回的）。
  void apply(CodeEdit edit, {String? kind, int? closer}) =>
      replace(edit.start, edit.end, edit.insert, selection: edit.selection, kind: kind, closer: closer);

  void _apply(int start, int end, String insert) {
    final first = _doc.lineOf(start);
    final oldLast = _doc.lineOf(end);
    _doc.replace(start, end, insert);
    _tokens = _tokens.shifted(start, end - start, insert.length);
    final delta = insert.length - (end - start);
    final moved = [
      for (final at in _closers)
        if (at < start) at else if (at >= end) at + delta,
    ];
    _closers
      ..clear()
      ..addAll(moved);
    _revision++;
    _log.add((revision: _revision, first: first, oldLast: oldLast, newLast: _doc.lineOf(start + insert.length)));
    if (_log.length > 200) _log.removeAt(0);
  }

  bool undo() {
    final changes = _history.undo();
    if (changes == null) return false;
    for (final change in changes.reversed) {
      _apply(change.start, change.start + change.inserted.length, change.removed);
    }
    _selection = _clamp(changes.first.before);
    _composing = TextRange.empty;
    _closers.clear();
    notifyListeners();
    return true;
  }

  bool redo() {
    final changes = _history.redo();
    if (changes == null) return false;
    for (final change in changes) {
      _apply(change.start, change.start + change.removed.length, change.inserted);
    }
    _selection = _clamp(changes.last.after);
    _composing = TextRange.empty;
    _closers.clear();
    notifyListeners();
    return true;
  }

  /// 之後的改動不併進上一步（存檔、貼上之後）。
  void sealHistory() => _history.seal();

  /// 拼音組字沒選字就結束：組字範圍裡音節之間的 U+2006 拿掉，游標跟著挪（見 ui/ime_commit.dart）。
  void settleComposing() {
    if (!isComposing) return;
    final range = _composing;
    final inside = range.textInside(text);
    if (!inside.contains('\u2006')) {
      _composing = TextRange.empty;
      notifyListeners();
      return;
    }
    final cleaned = inside.replaceAll('\u2006', '');
    int shift(int offset) {
      if (offset <= range.start) return offset;
      if (offset >= range.end) return offset - (inside.length - cleaned.length);
      final head = text.substring(range.start, offset);
      return offset - (head.length - head.replaceAll('\u2006', '').length);
    }

    final selection = _selection.copyWith(
      baseOffset: shift(_selection.baseOffset),
      extentOffset: shift(_selection.extentOffset),
    );
    replace(range.start, range.end, cleaned, selection: selection, kind: 'input');
  }
}

/// 存檔（⌘S／Ctrl+S）。
class _SaveIntent extends Intent {
  const _SaveIntent();
}

/// 打開搜尋（⌘F／Ctrl+F）。
class _FindIntent extends Intent {
  const _FindIntent();
}

/// 下一個、上一個搜尋結果（⌘G、Shift+⌘G、F3）。
class _FindNextIntent extends Intent {
  const _FindNextIntent(this.forward);
  final bool forward;
}

/// Tab、Shift+Tab：整行縮排、退一層。
class _IndentIntent extends Intent {
  const _IndentIntent(this.more);
  final bool more;
}

/// Esc：收起搜尋，或把選取收成游標（CodeMirror 的 simplifySelection）；都沒有時交給外層（收起面板）。
class _EscapeIntent extends Intent {
  const _EscapeIntent();
}

/// 一般的編輯動作：組字中、唯讀時（改字的）不接，交給輸入法或外層。
class _EditorAction<T extends Intent> extends ContextAction<T> {
  _EditorAction(this._enabled, this._run);

  final bool Function(T intent) _enabled;
  final Object? Function(T intent) _run;

  @override
  bool isEnabled(T intent, [BuildContext? context]) => _enabled(intent);

  @override
  Object? invoke(T intent, [BuildContext? context]) => _run(intent);
}

/// 程式碼編輯器。字級、行高照網頁端 fileEditor.css：觸控時 16（iOS 聚焦時不放大頁面）、滑鼠時 12.5，行高 1.6，等寬字照
/// 設定的「代码字体」；程式碼區在淺色、深色都是 code-bg 的深底（CodeMirror 的 look 是 dark）。
class CodeEditor extends StatefulWidget {
  const CodeEditor({
    super.key,
    required this.controller,
    this.focusNode,
    this.language,
    this.readOnly = false,
    this.autofocus = false,
    this.label,
    this.onSave,
  });

  final CodeEditorController controller;
  final FocusNode? focusNode;

  /// 上色的語言（highlight.js 的名稱，logic/editor_language.dart 照檔名選）；null 照純文字。
  final String? language;
  final bool readOnly;
  final bool autofocus;

  /// 無障礙名稱（檔名）。
  final String? label;

  /// ⌘S／Ctrl+S。
  final VoidCallback? onSave;

  @override
  State<CodeEditor> createState() => CodeEditorState();
}

/// 看不見的開頭（輸入法刪掉它就是在行首按了退格）。
const _lead = '\u200b';

class CodeEditorState extends State<CodeEditor>
    with TextInputClient, DeltaTextInputClient, WidgetsBindingObserver, UndoManagerClient {
  /// 焦點在某個程式碼編輯器（或它的搜尋列）裡：⌘F／Ctrl+F 是編輯器自己的搜尋，對話的搜尋不接。
  static bool get hasFocus =>
      FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<CodeEditorState>() != null;

  final _viewKey = GlobalKey();
  final _scroll = ScrollController();
  final _overlay = FloatPortalController(debugLabel: 'code-editor');
  final _magnifier = MagnifierController();
  final _magnifierInfo = ValueNotifier(MagnifierInfo.empty);
  final _regionGroup = Object();
  FocusNode? _ownFocus;

  FocusNode get _focus => widget.focusNode ?? (_ownFocus ??= FocusNode(debugLabel: 'CodeEditor'));
  CodeEditorController get _controller => widget.controller;
  RenderCodeEditor? get _render => _viewKey.currentContext?.findRenderObject() as RenderCodeEditor?;

  // ---- 輸入法 ----
  TextInputConnection? _connection;

  /// 最後交給輸入法的值（游標所在的那幾行，前面加 [_lead]）。
  TextEditingValue? _sent;

  /// 送出之後、尚未從輸入法的改動認出已生效的值與送出的時間（舊到新，最後一個是 [_sent]）。平台套用 setEditingState
  /// 之後不回報，之後的改動帶的「改之前的字」跟其中一個相同，才知道它（與更早送出的）已生效；送出超過
  /// [_settleAfter] 的當作已生效。
  final _unconfirmed = <({TextEditingValue value, DateTime at})>[];

  /// 輸入法最後一次改動之後手上的值（delta 帶的字、選取與組字範圍）。
  TextEditingValue? _ime;

  /// 正在套用輸入法送來的改動（控制器通知時不再回送）。
  var _fromInput = false;

  /// iOS 長按空白鍵移游標中。
  var _floating = false;
  Offset? _floatOrigin;

  // ---- 游標、選單 ----
  var _caretOn = false;
  Timer? _blink;
  var _toolbarShown = false;
  var _handlesShown = false;

  /// 滑鼠右鍵打開的選單位置（畫面座標）；null 時選單跟著選取。
  Offset? _menuAt;
  var _canPaste = false;

  /// 上下移游標時記著原本的橫向位置。
  double? _goalX;

  // ---- 手勢 ----
  PointerDeviceKind? _kind;
  TextSelection? _longPressWord;
  var _longPressCaret = false;
  var _dragUnit = 1;
  TextSelection? _dragOrigin;
  Offset? _dragAt;
  Timer? _autoScroll;
  Offset _handleShift = Offset.zero;

  // ---- 上色、搜尋 ----
  Timer? _highlightTimer;
  var _highlightedFor = -1;
  var _searchOpen = false;
  var _query = const CodeQuery();
  final _searchFocus = FocusNode(debugLabel: 'CodeEditor search');
  List<TextRange> _matches = const [];
  var _matchesFor = (-1, const CodeQuery());
  int _searchRequest = 0;

  int _seenRevision = -1;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_changed);
    _focus.addListener(_focusChanged);
    _scroll.addListener(_scrolled);
    WidgetsBinding.instance.addObserver(this);
    _seenRevision = _controller.revision;
    _scheduleHighlight(now: true);
    if (widget.autofocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !widget.readOnly) _focus.requestFocus();
      });
    }
  }

  @override
  void didUpdateWidget(CodeEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget;
    if (old.controller != widget.controller) {
      old.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
      _sent = null;
      _syncInput(force: true);
      _scheduleHighlight(now: true);
    }
    if (old.focusNode != widget.focusNode) {
      (old.focusNode ?? _ownFocus)?.removeListener(_focusChanged);
      _focus.addListener(_focusChanged);
    }
    if (old.language != widget.language) _scheduleHighlight(now: true);
    if (old.readOnly != widget.readOnly && widget.readOnly) _closeInput();
  }

  @override
  void dispose() {
    _controller.removeListener(_changed);
    _focus.removeListener(_focusChanged);
    _scroll.removeListener(_scrolled);
    WidgetsBinding.instance.removeObserver(this);
    _removePointerRoute();
    _closeInput();
    if (UndoManager.client == this) UndoManager.client = null;
    _blink?.cancel();
    _autoScroll?.cancel();
    _highlightTimer?.cancel();
    if (_magnifier.shown) _magnifier.hide(removeFromOverlay: true);
    _magnifierInfo.dispose();
    _scroll.dispose();
    _searchFocus.dispose();
    _ownFocus?.dispose();
    super.dispose();
  }

  bool get _ios => defaultTargetPlatform == TargetPlatform.iOS;
  bool get _apple => _ios || defaultTargetPlatform == TargetPlatform.macOS;
  bool _precise(PointerDeviceKind? kind) =>
      kind == PointerDeviceKind.mouse || kind == PointerDeviceKind.trackpad || kind == PointerDeviceKind.stylus;

  // ---- 控制器、焦點 ----

  void _changed() {
    if (!mounted) return;
    final textChanged = _controller.revision != _seenRevision;
    _seenRevision = _controller.revision;
    if (!_fromInput) _syncInput();
    if (textChanged) {
      _scheduleHighlight();
      _hideOverlay();
    }
    _restartBlink();
    _placeInputLater();
    _syncUndo();
    setState(() {});
  }

  // ---- 系統的復原（iOS 搖一搖、三指手勢、iPad 鍵盤的復原鍵；EditableText 也接這個） ----

  void _syncUndo() {
    if (_focus.hasFocus && UndoManager.client == this) {
      UndoManager.setUndoState(canUndo: _controller.canUndo, canRedo: _controller.canRedo);
    }
  }

  @override
  void handlePlatformUndo(UndoDirection direction) {
    if (direction == UndoDirection.undo) {
      undo();
    } else {
      redo();
    }
  }

  @override
  void undo() {
    if (!_editable) return;
    _controller.undo();
    _ensureVisible();
  }

  @override
  void redo() {
    if (!_editable) return;
    _controller.redo();
    _ensureVisible();
  }

  @override
  bool get canUndo => _controller.canUndo;

  @override
  bool get canRedo => _controller.canRedo;

  /// 鍵盤升起、轉向（畫面變小）：游標還在看得到的地方，輸入法的位置跟著更新（EditableText 的 didChangeMetrics）。
  @override
  void didChangeMetrics() {
    if (!_focus.hasFocus) return;
    _placeInputLater();
    _ensureVisible();
  }

  void _focusChanged() {
    if (!mounted) return;
    if (_focus.hasFocus) {
      _openInput();
      _installPointerRoute();
      UndoManager.client = this;
      _syncUndo();
      _restartBlink();
      _ensureVisible();
    } else {
      _controller.settleComposing();
      _removePointerRoute();
      _closeInput();
      if (UndoManager.client == this) UndoManager.client = null;
      _blink?.cancel();
      _caretOn = false;
      _hideOverlay();
      _goalX = null;
    }
    setState(() {});
  }

  void _requestFocus() {
    if (!_focus.hasFocus) {
      _focus.requestFocus();
    } else {
      _openInput();
    }
  }

  /// 游標閃爍（CodeMirror 1.2 秒一輪，亮暗各半）；動了選取或字就重新從亮開始。
  void _restartBlink() {
    _blink?.cancel();
    if (!_focus.hasFocus) {
      _caretOn = false;
      return;
    }
    _caretOn = true;
    _blink = Timer.periodic(const Duration(milliseconds: 600), (_) {
      if (mounted) setState(() => _caretOn = !_caretOn);
    });
  }

  // 手指按在編輯器外面、還在組字：先把組字確認成拿掉分隔字元的字母（點「保存」之前存的就是確認過的字）。
  var _routed = false;

  void _installPointerRoute() {
    if (_routed) return;
    _routed = true;
    GestureBinding.instance.pointerRouter.addGlobalRoute(_globalPointer);
  }

  void _removePointerRoute() {
    if (!_routed) return;
    _routed = false;
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_globalPointer);
  }

  void _globalPointer(PointerEvent event) {
    if (event is! PointerDownEvent || !_controller.isComposing) return;
    final render = _render;
    if (render == null || !render.attached || !render.hasSize) return;
    if ((Offset.zero & render.size).contains(render.globalToLocal(event.position))) return;
    _controller.settleComposing();
  }

  // ---- 輸入法 ----

  void _openInput() {
    if (widget.readOnly || !_focus.hasFocus) return;
    final connection = _connection;
    if (connection != null && connection.attached) {
      connection.show();
      return;
    }
    final dark = TapTheme.of(context).dark;
    _forgetInput();
    _connection = TextInput.attach(
      this,
      TextInputConfiguration(
        viewId: View.maybeOf(context)?.viewId,
        inputType: TextInputType.multiline,
        inputAction: TextInputAction.newline,
        keyboardAppearance: dark ? Brightness.dark : Brightness.light,
        autocorrect: false,
        enableSuggestions: platformEnableSuggestions(),
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
        textCapitalization: TextCapitalization.none,
        // 照輸入法的一次次改動套用，不照整個值（見 [updateEditingValueWithDeltas]）。
        enableDeltaModel: true,
      ),
    )..show();
    _syncInput(force: true);
    _placeInputLater();
  }

  void _closeInput() {
    final connection = _connection;
    _connection = null;
    _forgetInput();
    if (connection != null && connection.attached) connection.close();
  }

  /// 換了連線（或關掉）：輸入法手上的值從頭記。
  void _forgetInput() {
    _sent = null;
    _ime = null;
    _unconfirmed.clear();
  }

  /// 游標所在的那幾行（選取、組字跨到的行）交給輸入法的樣子。
  TextEditingValue _windowValue() {
    final doc = _controller.doc;
    final selection = _controller.selection;
    final composing = _controller.composing;
    var from = selection.start;
    var to = selection.end;
    if (_controller.isComposing) {
      from = math.min(from, composing.start);
      to = math.max(to, composing.end);
    }
    final start = doc.lineStart(doc.lineOf(from));
    final end = doc.lineEnd(doc.lineOf(to));
    int map(int offset) => offset - start + 1;
    return TextEditingValue(
      text: '$_lead${doc.text.substring(start, end)}',
      selection: TextSelection(
        baseOffset: map(selection.baseOffset),
        extentOffset: map(selection.extentOffset),
        affinity: selection.affinity,
      ),
      composing: _controller.isComposing
          ? TextRange(start: map(composing.start), end: map(composing.end))
          : TextRange.empty,
    );
  }

  void _syncInput({bool force = false}) {
    final connection = _connection;
    if (connection == null || !connection.attached) return;
    final value = _windowValue();
    if (!force && value == _sent) return;
    _send(value);
  }

  /// 交給輸入法（記著，等之後的改動認出它已生效）。
  void _send(TextEditingValue value) {
    _sent = value;
    _unconfirmed.add((value: value, at: clock.now()));
    if (_unconfirmed.length > 32) _unconfirmed.removeAt(0);
    _connection?.setEditingState(value);
  }

  /// 送出的值多久沒被認出就當作已生效（平台一來一回平常不到幾毫秒）。
  static const _settleAfter = Duration(seconds: 1);

  var _placeScheduled = false;

  /// 告訴輸入法編輯器在哪、游標與組字在哪（候選框、iOS 的游標放大照它放）。
  void _placeInputLater() {
    if (_placeScheduled || _connection == null) return;
    _placeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _placeScheduled = false;
      final connection = _connection;
      final render = _render;
      if (connection == null || !connection.attached || render == null || !render.attached || !render.hasSize) return;
      connection.setEditableSizeAndTransform(render.size, render.getTransformTo(null));
      final caret = render.caretRect(TextPosition(offset: _controller.selection.extentOffset));
      connection.setCaretRect(caret);
      if (_controller.isComposing) {
        final a = render.caretRect(TextPosition(offset: _controller.composing.start));
        final b = render.caretRect(TextPosition(offset: _controller.composing.end));
        connection.setComposingRect(Rect.fromPoints(a.topLeft, b.bottomRight));
      } else {
        connection.setComposingRect(caret);
      }
    });
  }

  @override
  TextEditingValue? get currentTextEditingValue => _sent;

  @override
  AutofillScope? get currentAutofillScope => null;

  /// 輸入法送來一批改動（delta）。每一筆都帶著輸入法改之前的字：照它認出輸入法當時手上的值（[_inputBefore]），以那個值
  /// 的游標（組字範圍）對齊這邊的游標（組字範圍），改動照離它多遠換到文件裡。不照這邊最後送出的值算整個值的差異：這邊
  /// 送出的值（套了規則、游標換到下一行）要等平台收到才生效，生效時也不回報，打得快時輸入法接著在舊的字上打。以前收
  /// 整個值、跟最後送出的值比，舊的字被當成新打的：換行後接著打時上一行又出現一次，自動補上的引號、右括號被換掉，退格
  /// 被吃掉或還原。
  @override
  void updateEditingValueWithDeltas(List<TextEditingDelta> deltas) {
    if (_sent == null || widget.readOnly) return;
    var changed = false;
    var edited = false;
    for (final delta in deltas) {
      final result = _take(delta);
      changed |= result != null;
      edited |= result ?? false;
    }
    if (!changed) return;
    _afterInput();
    if (edited) _ensureVisible();
  }

  /// 整個值的通知（不送 delta 的平台、元件測試）：跟最後交給輸入法的值比，換成一次改動。
  @override
  void updateEditingValue(TextEditingValue value) {
    final sent = _sent;
    if (sent == null || widget.readOnly) return;
    _unconfirmed.clear();
    final edited = _take(_deltaFrom(sent, value), before: sent);
    if (edited == null) return;
    _afterInput();
    if (edited) _ensureVisible();
  }

  /// 整個值換成一次改動。前後相同的部分不跨過原本的選取：在 `"` 前面打 `"` 時，改動是在游標處（不是在後面那個 `"`
  /// 之後）。
  static TextEditingDelta _deltaFrom(TextEditingValue sent, TextEditingValue value) {
    final old = sent.text;
    final now = value.text;
    if (old == now) {
      return TextEditingDeltaNonTextUpdate(oldText: old, selection: value.selection, composing: value.composing);
    }
    final previous = sent.selection;
    final prefixLimit = previous.isValid ? previous.start : old.length;
    final suffixLimit = previous.isValid ? old.length - previous.end : old.length;
    var prefix = 0;
    final shorter = math.min(math.min(old.length, now.length), prefixLimit);
    while (prefix < shorter && old.codeUnitAt(prefix) == now.codeUnitAt(prefix)) {
      prefix++;
    }
    var suffix = 0;
    while (suffix < suffixLimit &&
        suffix < old.length - prefix &&
        suffix < now.length - prefix &&
        old.codeUnitAt(old.length - 1 - suffix) == now.codeUnitAt(now.length - 1 - suffix)) {
      suffix++;
    }
    return TextEditingDeltaReplacement(
      oldText: old,
      replacementText: now.substring(prefix, now.length - suffix),
      replacedRange: TextRange(start: prefix, end: old.length - suffix),
      selection: value.selection,
      composing: value.composing,
    );
  }

  /// 輸入法改之前手上的值：輸入法上一次改動之後的值（這邊送出的值尚未生效），或送出尚未確認的值（平台套用了它）。字
  /// 相同的不只一個時（跳過補上的引號前後，字一樣、游標不同；選字時的組字跟更早送出的值），挑改動 [change] 最像從它
  /// 的游標（組字範圍）改起的（[_fit]）；一樣像時先挑輸入法自己的值，再挑送出的值裡最早的：平台照順序套用，認出的
  /// 這一個與更早送出的已生效、不再記著，後面送出的（可能一模一樣）可能尚未生效，照舊記著。都不是時是 null。
  TextEditingValue? _inputBefore(String text, ({int start, int end, String text})? change, {required bool composing}) {
    final ime = _ime;
    int fit(TextEditingValue value) => change == null ? 1 : _fit(value, change, composing: composing);
    var best = ime != null && ime.text == text ? fit(ime) : -1;
    var chosen = -1;
    for (var index = 0; index < _unconfirmed.length; index++) {
      final value = _unconfirmed[index].value;
      if (value.text != text) continue;
      final score = fit(value);
      if (score > best) {
        best = score;
        chosen = index;
      }
    }
    if (best < 0) return null;
    if (chosen < 0) return ime;
    final value = _unconfirmed[chosen].value;
    _unconfirmed.removeRange(0, chosen + 1);
    return value;
  }

  /// 輸入法的改動 [change]（改完是否還在組字是 [composing]）從 [value] 改起有多像：2 是一般的打字（組字中改在組字
  /// 範圍裡、選字換掉整段組字；換掉選取、在游標處打字、刪掉游標前面的字），1 是少見的（選字只換了組字的後半、換掉
  /// 游標前面的字），0 是不像。
  static int _fit(TextEditingValue value, ({int start, int end, String text}) change, {required bool composing}) {
    if (_composingIn(value)) {
      if (change.start < value.composing.start || change.end > value.composing.end) return 0;
      return composing || change.start == value.composing.start ? 2 : 1;
    }
    final selection = value.selection;
    if (!selection.isValid || change.end != selection.end || change.start > selection.start) return 0;
    if (change.start == selection.start || (change.text.isEmpty && selection.isCollapsed)) return 2;
    return 1;
  }

  /// 套用輸入法的一次改動（改之前的值是 [before]，沒給時照 [_inputBefore] 認）。沒有改到這邊時是 null，改了字是 true，
  /// 只改了選取、組字是 false。
  bool? _take(TextEditingDelta delta, {TextEditingValue? before}) {
    final old = delta.oldText;
    final change = switch (delta) {
      TextEditingDeltaInsertion() => (
        start: delta.insertionOffset,
        end: delta.insertionOffset,
        text: delta.textInserted,
      ),
      TextEditingDeltaDeletion() => (start: delta.deletedRange.start, end: delta.deletedRange.end, text: ''),
      TextEditingDeltaReplacement() => (
        start: delta.replacedRange.start,
        end: delta.replacedRange.end,
        text: delta.replacementText,
      ),
      _ => null,
    };
    final after = TextEditingValue(
      text: change == null ? old : old.replaceRange(change.start, change.end, change.text),
      selection: delta.selection,
      composing: delta.composing,
    );
    final composing = _composingIn(after);
    before ??= _inputBefore(old, change, composing: composing);
    _ime = after;
    // 長按空白鍵移游標時，輸入法自己的游標在它那一行裡移動：照框架這邊移的。
    if (change == null && _floating) return null;
    if (before == null || !before.selection.isValid) {
      // 認不出改之前的值（平台套用了更早送出、已不記得的值）。只改了選取、組字時不知道對到哪裡，只照它結束組字；改了字
      // 時游標當作在改動的地方。
      if (change == null) {
        if (!_controller.isComposing || composing) return null;
        _fromInput = true;
        _controller.select(_controller.selection);
        _fromInput = false;
        return false;
      }
      before = TextEditingValue(
        text: old,
        selection: TextSelection.collapsed(offset: change.end),
      );
    }
    final docComposing = _controller.isComposing;
    // 輸入法手上的值可能是舊的（這邊套了規則、換了行），但它的游標就是畫面上的游標：輸入法的錨點（在組字時是組字範圍，
    // 否則是選取）對齊文件的錨點（同樣），改動照離錨點多遠換到文件裡。
    var imeAnchor = _composingIn(before) ? before.composing : _rangeOf(before.selection);
    var edit = change;
    if (edit != null && _composingIn(before) && !docComposing) {
      // 這邊已選字、輸入法才收到更早送出的組字中的值：那段舊的組字畫面上沒有。退格照游標刪；打字、組字換掉的是整段舊的
      // 組字（框架把它縮成只插入多出來的字，先展開回整段），對到文件的游標，在游標處打。
      if (edit.text.isEmpty && !composing) {
        imeAnchor = _rangeOf(before.selection);
      } else {
        final start = math.min(before.composing.start, edit.start);
        final end = math.max(before.composing.end, edit.end);
        final grow = edit.text.length - (edit.end - edit.start);
        edit = (start: start, end: end, text: after.text.substring(start, end + grow));
      }
    }
    final docAnchor = docComposing ? _controller.composing : _rangeOf(_controller.selection);
    final length = _controller.doc.length;
    int toDoc(int offset, {bool end = false}) => _mapOffset(offset, imeAnchor, docAnchor, length, end: end);

    _fromInput = true;
    try {
      // 組字中：輸入法每次都給整段組字的字，直接換掉文件的組字範圍（兩邊的組字範圍長短不同時也對；輸入法手上的組字是
      // 舊的、換上的字跟它一樣時，框架給的是只改了選取的通知，組字的字照樣要換）。
      final range = _controller.composing;
      final marked = composing ? after.composing.textInside(after.text) : '';
      if (composing && docComposing && (edit != null || marked != range.textInside(_controller.text))) {
        int inside(int offset) => range.start + (offset - after.composing.start).clamp(0, marked.length);
        _controller.replace(
          range.start,
          range.end,
          marked,
          selection: TextSelection(
            baseOffset: inside(after.selection.baseOffset),
            extentOffset: inside(after.selection.extentOffset),
            affinity: after.selection.affinity,
          ),
          composing: TextRange(start: range.start, end: range.start + marked.length),
          kind: 'input',
        );
        return true;
      }
      if (edit == null) {
        // 只改了選取、組字：看不見的開頭裡的位置算在它後面。
        final lead = before.text.startsWith(_lead) ? _lead.length : 0;
        int at(int offset) => toDoc(math.max(offset, lead));
        _controller.select(
          TextSelection(
            baseOffset: at(after.selection.baseOffset),
            extentOffset: at(after.selection.extentOffset),
            affinity: after.selection.affinity,
          ),
          composing: composing
              ? TextRange(start: at(after.composing.start), end: at(after.composing.end))
              : TextRange.empty,
        );
        return false;
      }
      // 看不見的開頭被刪掉：刪掉這幾行前面的換行（在文件開頭時沒有可刪的）。
      final from = edit.start;
      final to = edit.end;
      final start = toDoc(from);
      final end = math.max(start, toDoc(to, end: true));
      final insert = edit.text.replaceAll(_lead, '');
      final added = from + edit.text.length;
      // 改之後的位置：改動前面的照舊，換上的字裡的照它在新字裡的位置，後面的照改之前的位置再挪。
      int at(int offset) {
        if (offset <= from) return toDoc(offset);
        if (offset <= added) return start + math.min(offset - from, insert.length);
        return start + insert.length + toDoc(offset - added + to, end: true) - end;
      }

      final selection = TextSelection(
        baseOffset: at(after.selection.baseOffset),
        extentOffset: at(after.selection.extentOffset),
        affinity: after.selection.affinity,
      );
      // 組字、選字照原樣；畫面上不在組字時才套規則。
      if (!composing && !docComposing) {
        _typed(start, end, insert, selection);
      } else {
        _controller.replace(
          start,
          end,
          insert,
          selection: selection,
          composing: composing
              ? TextRange(start: at(after.composing.start), end: at(after.composing.end))
              : TextRange.empty,
          kind: 'input',
        );
      }
      return true;
    } finally {
      _fromInput = false;
    }
  }

  static bool _composingIn(TextEditingValue value) => value.composing.isValid && !value.composing.isCollapsed;

  static TextRange _rangeOf(TextSelection selection) => TextRange(start: selection.start, end: selection.end);

  /// 輸入法的字裡的位置 [offset] 換成文件的位置：輸入法的錨點 [ime] 對齊文件的錨點 [doc]，錨點前後的字一個對一個，兩端
  /// 對兩端。收合的錨點（游標）上的位置當開頭時對到文件錨點的開頭，[end]（當結尾）時對到它的結尾：在游標處打的字換掉
  /// 文件裡選取的字或組字中的字。
  static int _mapOffset(int offset, TextRange ime, TextRange doc, int length, {bool end = false}) {
    final int result;
    if (offset < ime.start) {
      result = doc.start - (ime.start - offset);
    } else if (offset > ime.end) {
      result = doc.end + (offset - ime.end);
    } else if (ime.isCollapsed) {
      result = end ? doc.end : doc.start;
    } else if (offset == ime.start) {
      result = doc.start;
    } else if (offset == ime.end) {
      result = doc.end;
    } else {
      result = math.min(doc.end, doc.start + (offset - ime.start));
    }
    return result.clamp(0, length);
  }

  /// 打字（不在組字）：套上 CodeMirror 的規則。
  void _typed(int start, int end, String insert, TextSelection selection) {
    final doc = _controller.doc;
    final before = _controller.selection;
    if (insert == '\n') {
      if (end > start) _controller.replace(start, end, '', kind: 'newline');
      _controller.apply(newlineAt(doc, start, language: widget.language), kind: 'newline');
      return;
    }
    if (insert.length == 1 && end - start <= before.end - before.start) {
      final typed = typeBracket(
        doc,
        TextSelection(baseOffset: start, extentOffset: end),
        insert,
        closers: _controller.closers,
      );
      if (typed != null) {
        final closes = typed.insert.length == 2 || (typed.insert.length > 2 && start != end);
        _controller.apply(typed, kind: 'input', closer: closes ? typed.start + typed.insert.length - 1 : null);
        return;
      }
    }
    if (insert.isEmpty && end - start == 1 && before.isCollapsed && before.baseOffset == end) {
      final backspace = backspaceAt(doc, end);
      if (backspace != null) {
        _controller.apply(backspace, kind: 'delete');
        return;
      }
    }
    _controller.replace(start, end, insert, selection: selection, kind: insert.isEmpty ? 'delete' : 'input');
  }

  /// 套用輸入法的改動之後：跟輸入法手上的不一樣（套了規則、換了行、看不見的開頭被刪掉）時回送。之前送出的值尚未確認
  /// 生效時，最後送出的也要是現在的值：送出的值晚到時會蓋掉輸入法手上的值。
  void _afterInput() {
    final next = _windowValue();
    final settled = clock.now().subtract(_settleAfter);
    _unconfirmed.removeWhere((sent) => sent.at.isBefore(settled));
    if (next != _ime || (_unconfirmed.isNotEmpty && next != _sent)) {
      _send(next);
    } else {
      _sent = next;
    }
  }

  @override
  void performAction(TextInputAction action) {
    // 多行輸入：換行由輸入法當成字送進來（updateEditingValue），這裡不另外處理（跟 EditableText 一樣）。
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {
    final render = _render;
    if (render == null || !render.hasSize) return;
    switch (point.state) {
      case FloatingCursorDragState.Start:
        _floating = true;
        _goalX = null;
        _floatOrigin = render.caretRect(TextPosition(offset: _controller.selection.extentOffset)).center;
      case FloatingCursorDragState.Update:
        final origin = _floatOrigin;
        if (origin == null) return;
        final target = origin + (point.offset ?? Offset.zero);
        final inside = Offset(
          target.dx.clamp(render.gutterWidth, render.size.width),
          target.dy.clamp(0.0, render.size.height),
        );
        final position = render.positionAt(inside);
        _fromInput = true;
        _controller.select(TextSelection.collapsed(offset: position.offset, affinity: position.affinity));
        _fromInput = false;
        _ensureVisible();
      case FloatingCursorDragState.End:
        _floating = false;
        _floatOrigin = null;
        _syncInput(force: true);
    }
  }

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void connectionClosed() {
    _connection = null;
    _forgetInput();
    if (_focus.hasFocus) _focus.unfocus();
  }

  @override
  void showToolbar() => _showToolbar();

  @override
  void performSelector(String selectorName) {
    final intent = intentForMacOSSelector(selectorName);
    final context = _focus.context;
    if (intent != null && context != null) Actions.maybeInvoke(context, intent);
  }

  // ---- 上色 ----

  void _scheduleHighlight({bool now = false}) {
    _highlightTimer?.cancel();
    final language = widget.language;
    if (language == null || highlightLanguage(language) == null) {
      if (_controller.tokens.length > 0) _controller.tokens = CodeTokens.empty;
      return;
    }
    if (_highlightedFor == _controller.revision && !now) return;
    // 打字時先照改動平移（控制器做了），停手 150 毫秒再整份重算。
    _highlightTimer = Timer(now ? Duration.zero : const Duration(milliseconds: 150), _highlight);
  }

  Future<void> _highlight() async {
    final language = widget.language;
    if (language == null) return;
    final revision = _controller.revision;
    final runs = await highlightRunsLater(_controller.text, language, previewHighlightLimit);
    if (!mounted || _controller.revision != revision || widget.language != language) return;
    _highlightedFor = revision;
    _controller.tokens = runs == null ? CodeTokens.empty : CodeTokens.fromRuns(runs);
  }

  // ---- 位置、捲動 ----

  TextPosition _positionAt(Offset global) {
    final render = _render!;
    return render.positionAt(render.globalToLocal(global));
  }

  void _scrolled() {
    _placeInputLater();
    if (_toolbarShown || _handlesShown) setState(() {});
  }

  var _ensureScheduled = false;

  /// 游標在畫面外面時捲過去（上下各留 5，CodeMirror 的 scrollIntoView）。
  void _ensureVisible() {
    if (_ensureScheduled) return;
    _ensureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _ensureScheduled = false;
      final render = _render;
      if (!mounted || render == null || !render.hasSize || !_scroll.hasClients) return;
      final caret = render.caretRect(TextPosition(offset: _controller.selection.extentOffset));
      final margin = 5 * cssPx(context);
      var target = _scroll.offset;
      if (caret.top < margin) {
        target += caret.top - margin;
      } else if (caret.bottom > render.size.height - margin) {
        target += caret.bottom - (render.size.height - margin);
      }
      target = target.clamp(0.0, _scroll.position.maxScrollExtent);
      if (target != _scroll.offset) _scroll.jumpTo(target);
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  /// 拖著選取到編輯器上下緣外面時，一直往那邊捲。
  void _autoScrollWhile(Offset global, void Function(Offset global) extend) {
    _dragAt = global;
    _autoScroll ??= Timer.periodic(const Duration(milliseconds: 50), (_) {
      final render = _render;
      final at = _dragAt;
      if (!mounted || render == null || at == null || !_scroll.hasClients) return;
      final local = render.globalToLocal(at);
      double delta = 0;
      if (local.dy < 0) delta = local.dy;
      if (local.dy > render.size.height) delta = local.dy - render.size.height;
      if (delta == 0) return;
      final target = (_scroll.offset + delta.clamp(-40.0, 40.0)).clamp(0.0, _scroll.position.maxScrollExtent);
      _scroll.jumpTo(target);
      extend(at);
    });
  }

  void _stopAutoScroll() {
    _autoScroll?.cancel();
    _autoScroll = null;
    _dragAt = null;
  }

  // ---- 手勢（照 Flutter 輸入框在各平台的做法） ----

  void _onTapDown(TapDragDownDetails details) {
    _kind = details.kind;
    if (!_precise(details.kind)) return;
    // 滑鼠：按下就放游標，Shift 時延伸選取；連按兩下、三下選字、選整行（CodeMirror）。
    final position = _positionAt(details.globalPosition);
    _goalX = null;
    _menuAt = null;
    switch (details.consecutiveTapCount) {
      case 1:
        _dragUnit = 1;
        if (HardwareKeyboard.instance.isShiftPressed && _controller.selection.isValid) {
          _controller.select(_controller.selection.extendTo(position));
        } else {
          _controller.select(TextSelection.fromPosition(position));
        }
      case 2:
        _dragUnit = 2;
        _selectWord(position);
      default:
        _dragUnit = 3;
        _selectLine(position);
    }
    _dragOrigin = _controller.selection;
    _hideOverlay();
  }

  void _onSingleTapUp(TapDragUpDetails details) {
    final wasFocused = _focus.hasFocus;
    _requestFocus();
    if (_precise(details.kind)) return;
    final position = _positionAt(details.globalPosition);
    _goalX = null;
    final previous = _controller.selection;
    if (_ios) {
      final onRange = !previous.isCollapsed && position.offset >= previous.start && position.offset <= previous.end;
      final onCaret = previous.isCollapsed && previous.baseOffset == position.offset;
      if (wasFocused && (onRange || (onCaret && !widget.readOnly))) {
        _toggleToolbar();
        return;
      }
      // iOS 點一下：游標放在那個字的邊上（點在字的前半以前放開頭，否則放結尾）。
      final word = _render!.wordAt(position);
      final offset = position.offset <= word.start ? word.start : word.end;
      _controller.select(
        TextSelection.collapsed(
          offset: offset,
          affinity: offset == word.end ? TextAffinity.upstream : TextAffinity.downstream,
        ),
      );
      if (previous == _controller.selection && wasFocused && !widget.readOnly) {
        _toggleToolbar();
        return;
      }
    } else {
      _controller.select(TextSelection.fromPosition(position));
    }
    _hideOverlay();
  }

  void _onDoubleTapDown(TapDragDownDetails details) {
    if (_precise(details.kind)) return;
    _requestFocus();
    _selectWord(_positionAt(details.globalPosition));
    _showToolbar(handles: true);
  }

  void _onTripleTapDown(TapDragDownDetails details) {
    if (_precise(details.kind)) return;
    _selectLine(_positionAt(details.globalPosition));
    _showToolbar(handles: true);
  }

  void _selectWord(TextPosition position) {
    final word = _render!.wordAt(position);
    _controller.select(TextSelection(baseOffset: word.start, extentOffset: word.end));
  }

  /// 三下：選整行，含行尾的換行（CodeMirror 的 rangeForClick）。
  void _selectLine(TextPosition position) {
    final doc = _controller.doc;
    final line = doc.lineOf(position.offset);
    final end = doc.lineEnd(line);
    _controller.select(TextSelection(baseOffset: doc.lineStart(line), extentOffset: end < doc.length ? end + 1 : end));
  }

  void _onLongPressStart(LongPressStartDetails details) {
    final position = _positionAt(details.globalPosition);
    _goalX = null;
    _hideOverlay();
    // iOS 有焦點時長按是放大鏡加移游標；沒有焦點或唯讀時選字（Flutter 輸入框的做法）。
    if (_ios && _focus.hasFocus && !widget.readOnly) {
      _longPressCaret = true;
      _controller.select(TextSelection.fromPosition(position));
    } else {
      _longPressCaret = false;
      _requestFocus();
      _selectWord(position);
      _longPressWord = _controller.selection;
      HapticFeedback.selectionClick();
    }
    _showMagnifier(details.globalPosition);
  }

  void _onLongPressMove(LongPressMoveUpdateDetails details) {
    void extend(Offset global) {
      final position = _positionAt(global);
      if (_longPressCaret) {
        _controller.select(TextSelection.fromPosition(position));
      } else {
        final origin = _longPressWord ?? _controller.selection;
        final word = _render!.wordAt(position);
        _controller.select(
          position.offset < origin.start
              ? TextSelection(baseOffset: origin.end, extentOffset: word.start)
              : TextSelection(baseOffset: origin.start, extentOffset: math.max(origin.end, word.end)),
        );
      }
      _showMagnifier(global);
    }

    extend(details.globalPosition);
    _autoScrollWhile(details.globalPosition, extend);
  }

  void _onLongPressEnd(LongPressEndDetails details) {
    _stopAutoScroll();
    _hideMagnifier();
    _longPressWord = null;
    _longPressCaret = false;
    if (_focus.hasFocus || !_controller.selection.isCollapsed) _showToolbar(handles: true);
  }

  void _onDragStart(TapDragStartDetails details) {
    if (!_precise(details.kind)) return;
    _dragOrigin ??= _controller.selection;
  }

  void _onDragUpdate(TapDragUpdateDetails details) {
    if (!_precise(details.kind)) return;
    void extend(Offset global) {
      final origin = _dragOrigin ?? _controller.selection;
      final position = _positionAt(global);
      switch (_dragUnit) {
        case 1:
          _controller.select(origin.copyWith(extentOffset: position.offset, affinity: position.affinity));
        case 2:
          final word = _render!.wordAt(position);
          _controller.select(
            position.offset < origin.start
                ? TextSelection(baseOffset: origin.end, extentOffset: word.start)
                : TextSelection(baseOffset: origin.start, extentOffset: math.max(origin.end, word.end)),
          );
        default:
          final doc = _controller.doc;
          final line = doc.lineOf(position.offset);
          final end = doc.lineEnd(line);
          _controller.select(
            position.offset < origin.start
                ? TextSelection(baseOffset: origin.end, extentOffset: doc.lineStart(line))
                : TextSelection(baseOffset: origin.start, extentOffset: end < doc.length ? end + 1 : end),
          );
      }
    }

    extend(details.globalPosition);
    _autoScrollWhile(details.globalPosition, extend);
  }

  void _onDragEnd(TapDragEndDetails details) {
    _stopAutoScroll();
    _dragOrigin = null;
  }

  /// 滑鼠右鍵：按在選取外面時先把游標移過去，再在滑鼠的位置打開選單。
  void _onSecondaryTapDown(TapDownDetails details) {
    _requestFocus();
    final position = _positionAt(details.globalPosition);
    final selection = _controller.selection;
    if (selection.isCollapsed || position.offset < selection.start || position.offset > selection.end) {
      _controller.select(TextSelection.fromPosition(position));
    }
    _menuAt = details.globalPosition;
    _showToolbar();
  }

  // ---- 放大鏡（iOS） ----

  void _showMagnifier(Offset global) {
    if (!_ios) return;
    final render = _render;
    if (render == null || !render.hasSize) return;
    final caret = render.caretRect(TextPosition(offset: _controller.selection.extentOffset));
    final row = render.rowRect(TextPosition(offset: _controller.selection.extentOffset));
    Rect toGlobal(Rect rect) => MatrixUtils.transformRect(render.getTransformTo(null), rect);
    _magnifierInfo.value = MagnifierInfo(
      globalGesturePosition: global,
      caretRect: toGlobal(caret),
      fieldBounds: toGlobal(Offset.zero & render.size),
      currentLineBoundaries: toGlobal(row),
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

  // ---- 選單與把手 ----

  void _showToolbar({bool handles = false}) {
    _toolbarShown = true;
    if (handles && !_precise(_kind)) _handlesShown = true;
    _overlay.show();
    Clipboard.hasStrings().then((has) {
      if (mounted && has != _canPaste) setState(() => _canPaste = has);
    });
    setState(() {});
  }

  void _toggleToolbar() {
    if (_toolbarShown) {
      _toolbarShown = false;
      if (!_handlesShown) _overlay.hide();
      setState(() {});
    } else {
      _showToolbar(handles: !_controller.selection.isCollapsed);
    }
  }

  void _hideOverlay() {
    if (!_toolbarShown && !_handlesShown) return;
    _toolbarShown = false;
    _handlesShown = false;
    _menuAt = null;
    _overlay.hide();
    if (mounted) setState(() {});
  }

  List<ContextMenuButtonItem> _menuItems() {
    final selection = _controller.selection;
    final editable = !widget.readOnly;
    final ranged = selection.isValid && !selection.isCollapsed;
    final everything = selection.start == 0 && selection.end == _controller.text.length;
    return [
      if (editable && ranged)
        ContextMenuButtonItem(type: ContextMenuButtonType.cut, onPressed: () => _cutOrCopy(cut: true)),
      if (ranged) ContextMenuButtonItem(type: ContextMenuButtonType.copy, onPressed: _cutOrCopy),
      if (editable && _canPaste) ContextMenuButtonItem(type: ContextMenuButtonType.paste, onPressed: _paste),
      if (!everything && _controller.text.isNotEmpty)
        ContextMenuButtonItem(
          type: ContextMenuButtonType.selectAll,
          onPressed: () {
            _controller.select(TextSelection(baseOffset: 0, extentOffset: _controller.text.length));
            _showToolbar(handles: true);
          },
        ),
    ];
  }

  Future<void> _cutOrCopy({bool cut = false}) async {
    final selection = _controller.selection;
    if (!selection.isValid || selection.isCollapsed) return;
    await Clipboard.setData(ClipboardData(text: selection.textInside(_controller.text)));
    if (cut && !widget.readOnly) {
      _controller.replace(selection.start, selection.end, '', kind: 'delete');
      _controller.sealHistory();
    } else if (_ios) {
      // iOS 拷贝之後收起選單、游標停在選取的結尾（系統的做法）。
      _controller.select(TextSelection.collapsed(offset: selection.end));
    }
    _hideOverlay();
  }

  Future<void> _paste() async {
    if (widget.readOnly) return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || !mounted) return;
    final selection = _controller.selection;
    _controller.replace(selection.start, selection.end, text.replaceAll('\r\n', '\n'), kind: 'paste');
    _controller.sealHistory();
    _hideOverlay();
    _ensureVisible();
  }

  Widget _overlayChild(BuildContext context, OverlayChildLayoutInfo info) {
    return ListenableBuilder(
      listenable: Listenable.merge([_controller, _scroll]),
      builder: (context, _) {
        final render = _render;
        if (render == null || !render.attached || !render.hasSize) return const SizedBox.shrink();
        Offset toOverlay(Offset local) => MatrixUtils.transformPoint(info.childPaintTransform, local);
        final selection = _controller.selection;
        if (!selection.isValid) return const SizedBox.shrink();
        final ends = render.selectionEnds(selection);
        final visible = Offset.zero & render.size;
        final children = <Widget>[];
        if (_handlesShown && !selection.isCollapsed) {
          for (final type in [TextSelectionHandleType.left, TextSelectionHandleType.right]) {
            final caret = type == TextSelectionHandleType.left ? ends.start : ends.end;
            if (!visible.inflate(1).contains(caret.bottomLeft)) continue;
            children.add(_handle(context, type, toOverlay(caret.bottomLeft), caret.height));
          }
        }
        if (_toolbarShown) {
          final Offset above;
          final Offset below;
          final menuAt = _menuAt;
          if (menuAt != null) {
            above = below = toOverlay(render.globalToLocal(menuAt));
          } else {
            final top = ends.start.top.clamp(0.0, render.size.height);
            final bottom = ends.end.bottom.clamp(0.0, render.size.height);
            final left = selection.isCollapsed || (ends.start.top - ends.end.top).abs() > 1
                ? (selection.isCollapsed ? ends.start.left : render.textBounds.center.dx)
                : (ends.start.left + ends.end.left) / 2;
            above = toOverlay(Offset(left, top));
            below = toOverlay(Offset(left, bottom));
          }
          final items = _menuItems();
          if (items.isNotEmpty) {
            children.add(
              Positioned.fill(
                child: TapRegion(
                  groupId: _regionGroup,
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

  /// 選取兩端的把手（iOS 的樣子）：拖動時改那一端，手指跟字差的距離記在開始拖的那一刻。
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
        groupId: _regionGroup,
        child: ExcludeSemantics(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            dragStartBehavior: DragStartBehavior.down,
            onPanStart: (details) {
              final render = _render!;
              final selection = _controller.selection;
              final ends = render.selectionEnds(selection);
              final caret = start ? ends.start : ends.end;
              _handleShift = render.localToGlobal(caret.center) - details.globalPosition;
              _toolbarShown = false;
              setState(() {});
            },
            onPanUpdate: (details) => _dragHandle(start, details.globalPosition),
            onPanEnd: (_) {
              _stopAutoScroll();
              _hideMagnifier();
              _showToolbar(handles: true);
            },
            onPanCancel: () {
              _stopAutoScroll();
              _hideMagnifier();
            },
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

  void _dragHandle(bool start, Offset global) {
    void move(Offset at) {
      final position = _positionAt(at + _handleShift);
      final selection = _controller.selection;
      final other = start ? selection.end : selection.start;
      if (position.offset == other) return;
      _controller.select(TextSelection(baseOffset: other, extentOffset: position.offset));
      _showMagnifier(at + _handleShift);
    }

    move(global);
    _autoScrollWhile(global, move);
  }

  // ---- 鍵盤的動作 ----

  bool get _editable => !widget.readOnly && !_controller.isComposing;

  /// 向前、向後一個字（照字形群，不切開表情、組合字）。
  int _charStep(int offset, bool forward) {
    final doc = _controller.doc;
    final line = doc.lineOf(offset);
    final start = doc.lineStart(line);
    final end = doc.lineEnd(line);
    if (forward) {
      if (offset >= end) return math.min(doc.length, offset + 1);
      final painter = _render?.painterOf(line);
      final next = painter?.getOffsetAfter(offset - start);
      return next == null ? offset + 1 : start + next;
    }
    if (offset <= start) return math.max(0, offset - 1);
    final painter = _render?.painterOf(line);
    final previous = painter?.getOffsetBefore(offset - start);
    return previous == null ? offset - 1 : start + previous;
  }

  /// 一組字的邊界（CodeMirror 的 moveByGroup：先跳過空白，再走過同一類的字；行尾、行首時跨一行）。
  int _groupStep(int offset, bool forward) {
    final doc = _controller.doc;
    final line = doc.lineOf(offset);
    final start = doc.lineStart(line);
    final end = doc.lineEnd(line);
    if (forward && offset >= end) return math.min(doc.length, offset + 1);
    if (!forward && offset <= start) return math.max(0, offset - 1);
    int category(String char) {
      if (char.trim().isEmpty) return 0;
      return RegExp(r'[\p{L}\p{N}_]', unicode: true).hasMatch(char) ? 1 : 2;
    }

    var at = offset;
    int? kind;
    while (forward ? at < end : at > start) {
      final char = doc.text[forward ? at : at - 1];
      final here = category(char);
      if (kind == null || kind == 0) {
        kind = here;
      } else if (here != kind) {
        break;
      }
      at += forward ? 1 : -1;
    }
    return at;
  }

  /// Home／End：先到這一列（換行出來的那一段）的頭尾，已經在那裡時到整行的頭尾；往前時先停在縮排的後面。
  int _lineStep(int offset, bool forward) {
    final render = _render;
    final doc = _controller.doc;
    final line = doc.lineOf(offset);
    final start = doc.lineStart(line);
    final end = doc.lineEnd(line);
    var target = forward ? end : start;
    if (render != null) {
      final row = render.rowRange(
        TextPosition(offset: offset, affinity: forward ? TextAffinity.upstream : TextAffinity.downstream),
      );
      final rowTarget = forward ? row.end : row.start;
      if (rowTarget != offset) target = rowTarget;
    }
    if (!forward && target == start && end > start) {
      final space = leadingSpace(doc.lineText(line)).length;
      if (space > 0 && offset != start + space) target = start + space;
    }
    return target;
  }

  void _move(TextSelection Function(TextSelection selection) next, {bool vertical = false}) {
    if (!vertical) _goalX = null;
    _controller.select(next(_controller.selection));
    _hideOverlay();
    _ensureVisible();
  }

  TextSelection _moved(TextSelection selection, int offset, bool collapse, {TextAffinity? affinity}) => collapse
      ? TextSelection.collapsed(offset: offset, affinity: affinity ?? TextAffinity.downstream)
      : selection.copyWith(extentOffset: offset, affinity: affinity);

  void _vertical(bool forward, bool collapse, {bool page = false}) {
    final render = _render;
    if (render == null) return;
    final selection = _controller.selection;
    final head = TextPosition(offset: selection.extentOffset, affinity: selection.affinity);
    final caret = render.caretRect(head);
    _goalX ??= caret.left;
    final rows = page ? math.max(1, ((render.size.height - 5) / render.metrics.row).floor()) : 1;
    final target = render.verticalFrom(head, _goalX!, forward: forward, rows: rows);
    if (page && _scroll.hasClients) {
      final delta = (forward ? 1 : -1) * rows * render.metrics.row;
      _scroll.jumpTo((_scroll.offset + delta).clamp(0.0, _scroll.position.maxScrollExtent));
    }
    _move((selection) => _moved(selection, target.offset, collapse, affinity: target.affinity), vertical: true);
  }

  void _delete(int Function(int offset) to, {bool characterBackspace = false}) {
    if (!_editable) return;
    final selection = _controller.selection;
    if (!selection.isCollapsed) {
      _controller.replace(selection.start, selection.end, '', kind: 'delete');
    } else {
      final offset = selection.baseOffset;
      if (characterBackspace) {
        final rule = backspaceAt(_controller.doc, offset);
        if (rule != null) {
          _controller.apply(rule, kind: 'delete');
          _ensureVisible();
          return;
        }
      }
      final other = to(offset);
      if (other == offset) return;
      _controller.replace(math.min(offset, other), math.max(offset, other), '', kind: 'delete');
    }
    _ensureVisible();
  }

  void _indent(bool more) {
    if (!_editable) return;
    final doc = _controller.doc;
    final edit = more ? indentMore(doc, _controller.selection) : indentLess(doc, _controller.selection);
    if (edit != null) _controller.apply(edit, kind: 'indent');
    _ensureVisible();
  }

  Object? _escape() {
    if (_searchOpen) {
      _closeSearch();
      return null;
    }
    final selection = _controller.selection;
    if (!selection.isCollapsed) {
      _controller.select(TextSelection.collapsed(offset: selection.extentOffset));
      _hideOverlay();
    }
    return null;
  }

  bool _canEscape() => _searchOpen || !_controller.selection.isCollapsed;

  late final Map<Type, Action<Intent>> _actions = {
    ExtendSelectionByCharacterIntent: _EditorAction<ExtendSelectionByCharacterIntent>((_) => !_controller.isComposing, (
      intent,
    ) {
      _move((selection) {
        if (intent.collapseSelection && !selection.isCollapsed) {
          return TextSelection.collapsed(offset: intent.forward ? selection.end : selection.start);
        }
        return _moved(selection, _charStep(selection.extentOffset, intent.forward), intent.collapseSelection);
      });
      return null;
    }),
    ExtendSelectionToNextWordBoundaryIntent: _EditorAction<ExtendSelectionToNextWordBoundaryIntent>(
      (_) => !_controller.isComposing,
      (intent) {
        _move(
          (selection) =>
              _moved(selection, _groupStep(selection.extentOffset, intent.forward), intent.collapseSelection),
        );
        return null;
      },
    ),
    ExtendSelectionToLineBreakIntent: _EditorAction<ExtendSelectionToLineBreakIntent>((_) => !_controller.isComposing, (
      intent,
    ) {
      _move(
        (selection) => _moved(
          selection,
          _lineStep(selection.extentOffset, intent.forward),
          intent.collapseSelection,
          affinity: intent.forward ? TextAffinity.upstream : TextAffinity.downstream,
        ),
      );
      return null;
    }),
    ExtendSelectionVerticallyToAdjacentLineIntent: _EditorAction<ExtendSelectionVerticallyToAdjacentLineIntent>(
      (_) => !_controller.isComposing,
      (intent) {
        _vertical(intent.forward, intent.collapseSelection);
        return null;
      },
    ),
    ExtendSelectionVerticallyToAdjacentPageIntent: _EditorAction<ExtendSelectionVerticallyToAdjacentPageIntent>(
      (_) => !_controller.isComposing,
      (intent) {
        _vertical(intent.forward, intent.collapseSelection, page: true);
        return null;
      },
    ),
    ExtendSelectionToDocumentBoundaryIntent: _EditorAction<ExtendSelectionToDocumentBoundaryIntent>(
      (_) => !_controller.isComposing,
      (intent) {
        _move((selection) => _moved(selection, intent.forward ? _controller.text.length : 0, intent.collapseSelection));
        return null;
      },
    ),
    DeleteCharacterIntent: _EditorAction<DeleteCharacterIntent>((_) => _editable, (intent) {
      _delete((offset) => _charStep(offset, intent.forward), characterBackspace: !intent.forward);
      return null;
    }),
    DeleteToNextWordBoundaryIntent: _EditorAction<DeleteToNextWordBoundaryIntent>((_) => _editable, (intent) {
      _delete((offset) => _groupStep(offset, intent.forward));
      return null;
    }),
    DeleteToLineBreakIntent: _EditorAction<DeleteToLineBreakIntent>((_) => _editable, (intent) {
      _delete((offset) {
        final target = _lineStep(offset, intent.forward);
        return target == offset ? _charStep(offset, intent.forward) : target;
      });
      return null;
    }),
    SelectAllTextIntent: _EditorAction<SelectAllTextIntent>((_) => !_controller.isComposing, (_) {
      _move((_) => TextSelection(baseOffset: 0, extentOffset: _controller.text.length));
      return null;
    }),
    CopySelectionTextIntent: _EditorAction<CopySelectionTextIntent>(
      (intent) => !_controller.selection.isCollapsed && (!intent.collapseSelection || _editable),
      (intent) {
        unawaited(_cutOrCopy(cut: intent.collapseSelection));
        return null;
      },
    ),
    PasteTextIntent: _EditorAction<PasteTextIntent>((_) => _editable, (_) {
      unawaited(_paste());
      return null;
    }),
    UndoTextIntent: _EditorAction<UndoTextIntent>((_) => _editable, (_) {
      undo();
      return null;
    }),
    RedoTextIntent: _EditorAction<RedoTextIntent>((_) => _editable, (_) {
      redo();
      return null;
    }),
    _SaveIntent: _EditorAction<_SaveIntent>((_) => widget.onSave != null, (_) {
      _controller.settleComposing();
      _controller.sealHistory();
      widget.onSave?.call();
      return null;
    }),
    _FindIntent: _EditorAction<_FindIntent>((_) => true, (_) {
      _openSearch();
      return null;
    }),
    _FindNextIntent: _EditorAction<_FindNextIntent>((_) => _query.valid, (intent) {
      _findStep(intent.forward);
      return null;
    }),
    _IndentIntent: _EditorAction<_IndentIntent>((_) => _editable, (intent) {
      _indent(intent.more);
      return null;
    }),
    _EscapeIntent: _EditorAction<_EscapeIntent>((_) => _canEscape(), (_) => _escape()),
  };

  Map<ShortcutActivator, Intent> get _shortcuts {
    final apple = _apple;
    SingleActivator mod(LogicalKeyboardKey key, {bool shift = false}) =>
        apple ? SingleActivator(key, meta: true, shift: shift) : SingleActivator(key, control: true, shift: shift);
    SingleActivator word(LogicalKeyboardKey key, {bool shift = false}) =>
        apple ? SingleActivator(key, alt: true, shift: shift) : SingleActivator(key, control: true, shift: shift);
    const left = LogicalKeyboardKey.arrowLeft;
    const right = LogicalKeyboardKey.arrowRight;
    const up = LogicalKeyboardKey.arrowUp;
    const down = LogicalKeyboardKey.arrowDown;
    const home = LogicalKeyboardKey.home;
    const end = LogicalKeyboardKey.end;
    const backspace = LogicalKeyboardKey.backspace;
    const delete = LogicalKeyboardKey.delete;
    return {
      for (final shift in const [false, true]) ...{
        SingleActivator(left, shift: shift): ExtendSelectionByCharacterIntent(
          forward: false,
          collapseSelection: !shift,
        ),
        SingleActivator(right, shift: shift): ExtendSelectionByCharacterIntent(
          forward: true,
          collapseSelection: !shift,
        ),
        word(left, shift: shift): ExtendSelectionToNextWordBoundaryIntent(forward: false, collapseSelection: !shift),
        word(right, shift: shift): ExtendSelectionToNextWordBoundaryIntent(forward: true, collapseSelection: !shift),
        SingleActivator(up, shift: shift): ExtendSelectionVerticallyToAdjacentLineIntent(
          forward: false,
          collapseSelection: !shift,
        ),
        SingleActivator(down, shift: shift): ExtendSelectionVerticallyToAdjacentLineIntent(
          forward: true,
          collapseSelection: !shift,
        ),
        SingleActivator(home, shift: shift): ExtendSelectionToLineBreakIntent(
          forward: false,
          collapseSelection: !shift,
        ),
        SingleActivator(end, shift: shift): ExtendSelectionToLineBreakIntent(forward: true, collapseSelection: !shift),
        SingleActivator(LogicalKeyboardKey.pageUp, shift: shift): ExtendSelectionVerticallyToAdjacentPageIntent(
          forward: false,
          collapseSelection: !shift,
        ),
        SingleActivator(LogicalKeyboardKey.pageDown, shift: shift): ExtendSelectionVerticallyToAdjacentPageIntent(
          forward: true,
          collapseSelection: !shift,
        ),
        if (apple) ...{
          SingleActivator(left, meta: true, shift: shift): ExtendSelectionToLineBreakIntent(
            forward: false,
            collapseSelection: !shift,
          ),
          SingleActivator(right, meta: true, shift: shift): ExtendSelectionToLineBreakIntent(
            forward: true,
            collapseSelection: !shift,
          ),
          SingleActivator(up, meta: true, shift: shift): ExtendSelectionToDocumentBoundaryIntent(
            forward: false,
            collapseSelection: !shift,
          ),
          SingleActivator(down, meta: true, shift: shift): ExtendSelectionToDocumentBoundaryIntent(
            forward: true,
            collapseSelection: !shift,
          ),
        } else ...{
          SingleActivator(home, control: true, shift: shift): ExtendSelectionToDocumentBoundaryIntent(
            forward: false,
            collapseSelection: !shift,
          ),
          SingleActivator(end, control: true, shift: shift): ExtendSelectionToDocumentBoundaryIntent(
            forward: true,
            collapseSelection: !shift,
          ),
        },
      },
      const SingleActivator(backspace): const DeleteCharacterIntent(forward: false),
      const SingleActivator(backspace, shift: true): const DeleteCharacterIntent(forward: false),
      const SingleActivator(delete): const DeleteCharacterIntent(forward: true),
      word(backspace): const DeleteToNextWordBoundaryIntent(forward: false),
      word(delete): const DeleteToNextWordBoundaryIntent(forward: true),
      if (apple) const SingleActivator(backspace, meta: true): const DeleteToLineBreakIntent(forward: false),
      if (apple) const SingleActivator(delete, meta: true): const DeleteToLineBreakIntent(forward: true),
      mod(LogicalKeyboardKey.keyA): const SelectAllTextIntent(SelectionChangedCause.keyboard),
      mod(LogicalKeyboardKey.keyC): CopySelectionTextIntent.copy,
      mod(LogicalKeyboardKey.keyX): const CopySelectionTextIntent.cut(SelectionChangedCause.keyboard),
      mod(LogicalKeyboardKey.keyV): const PasteTextIntent(SelectionChangedCause.keyboard),
      mod(LogicalKeyboardKey.keyZ): const UndoTextIntent(SelectionChangedCause.keyboard),
      mod(LogicalKeyboardKey.keyZ, shift: true): const RedoTextIntent(SelectionChangedCause.keyboard),
      if (!apple) mod(LogicalKeyboardKey.keyY): const RedoTextIntent(SelectionChangedCause.keyboard),
      mod(LogicalKeyboardKey.keyS): const _SaveIntent(),
      mod(LogicalKeyboardKey.keyF): const _FindIntent(),
      mod(LogicalKeyboardKey.keyG): const _FindNextIntent(true),
      mod(LogicalKeyboardKey.keyG, shift: true): const _FindNextIntent(false),
      const SingleActivator(LogicalKeyboardKey.f3): const _FindNextIntent(true),
      const SingleActivator(LogicalKeyboardKey.f3, shift: true): const _FindNextIntent(false),
      const SingleActivator(LogicalKeyboardKey.tab): const _IndentIntent(true),
      const SingleActivator(LogicalKeyboardKey.tab, shift: true): const _IndentIntent(false),
      const SingleActivator(LogicalKeyboardKey.escape): const _EscapeIntent(),
    };
  }

  // ---- 搜尋 ----

  /// ⌘F：打開搜尋（選了一段不到 100 字的字時拿它當搜尋的字，換行寫成 \n），游標放進搜尋框。
  void _openSearch() {
    final selected = _controller.selection;
    final text = selected.isCollapsed || selected.end - selected.start > 100
        ? ''
        : selected.textInside(_controller.text).replaceAll('\n', r'\n');
    setState(() {
      _searchOpen = true;
      if (text.isNotEmpty) _query = _query.copyWith(search: text);
      _searchRequest++;
    });
  }

  void _closeSearch() {
    setState(() => _searchOpen = false);
    _focus.requestFocus();
  }

  List<TextRange> get _currentMatches {
    if (!_searchOpen || !_query.valid) return const [];
    final key = (_controller.revision, _query);
    if (_matchesFor != key) {
      _matchesFor = key;
      _matches = _query.matches(_controller.text);
    }
    return _matches;
  }

  void _findStep(bool forward) {
    final text = _controller.text;
    final current = rangeOf(_controller.selection);
    final found = forward ? _query.next(text, current) : _query.previous(text, current);
    if (found == null) return;
    _controller.select(TextSelection(baseOffset: found.start, extentOffset: found.end));
    _ensureVisible();
  }

  void _replaceNext() {
    if (widget.readOnly || !_query.valid) return;
    final text = _controller.text;
    final selection = _controller.selection;
    final match = _query.next(text, TextRange.collapsed(selection.start));
    final at = match ?? (_query.matches(text, from: selection.start, limit: 1).firstOrNull);
    if (at == null) return;
    if (at.start == selection.start && at.end == selection.end) {
      final replacement = _query.replacementFor(text, at);
      _controller.replace(at.start, at.end, replacement, kind: 'replace');
      _controller.sealHistory();
      final after = TextRange.collapsed(at.start + replacement.length);
      final next = _query.next(_controller.text, after);
      if (next != null) _controller.select(TextSelection(baseOffset: next.start, extentOffset: next.end));
    } else {
      _controller.select(TextSelection(baseOffset: at.start, extentOffset: at.end));
    }
    _ensureVisible();
  }

  void _replaceAll() {
    if (widget.readOnly || !_query.valid) return;
    final text = _controller.text;
    final matches = _query.matches(text, limit: 1 << 20);
    if (matches.isEmpty) return;
    final out = StringBuffer();
    var at = 0;
    for (final match in matches) {
      out
        ..write(text.substring(at, match.start))
        ..write(_query.replacementFor(text, match));
      at = match.end;
    }
    out.write(text.substring(at));
    _controller.replace(0, text.length, out.toString(), selection: _controller.selection, kind: 'replace');
    _controller.sealHistory();
  }

  // ---- 標示 ----

  CodeMarks _marks() {
    final selection = _controller.selection;
    if (!selection.isValid) return CodeMarks.none;
    final text = _controller.text;
    final search = _currentMatches;
    TextRange? current;
    for (final match in search) {
      if (match.start == selection.start && match.end == selection.end) current = match;
    }
    // 相同的字（highlightSelectionMatches）：選了一段 1 到 200 字的字時，標出其他一樣的地方（超過 100 個時不標）。
    var same = const <TextRange>[];
    if (!selection.isCollapsed && selection.end - selection.start <= 200) {
      final query = selection.textInside(text);
      final found = <TextRange>[];
      var at = text.indexOf(query);
      while (at >= 0 && found.length <= 100) {
        if (at + query.length <= selection.start || at >= selection.end) {
          found.add(TextRange(start: at, end: at + query.length));
        }
        at = text.indexOf(query, at + 1);
      }
      if (found.length <= 100) same = found;
    }
    BracketMatch? bracket;
    if (selection.isCollapsed) {
      final tokens = _controller.tokens;
      bracket = matchBracket(text, selection.baseOffset, same: (a, b) => tokens.kindAt(a) == tokens.kindAt(b));
    }
    return CodeMarks(search: search, current: current, same: same, bracket: bracket);
  }

  // ---- 畫面 ----

  @override
  Widget build(BuildContext context) {
    final colors = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    // fileEditor.css：觸控時 16（iOS 聚焦時字小於 16 會放大頁面），滑鼠時 12.5；行高 1.6。
    final size = touch ? 16.0 : 12.5 * k;
    final look = CodeLook(
      style: TapText.mono(size, height: size * 1.6, color: colors.codeFg),
      k: k,
      colors: colors,
    );
    final text = _controller.text;
    final selection = _controller.selection;
    Widget editor = Scrollable(
      controller: _scroll,
      axisDirection: AxisDirection.down,
      excludeFromSemantics: true,
      viewportBuilder: (context, offset) => CodeEditorView(
        key: _viewKey,
        controller: _controller,
        offset: offset,
        look: look,
        focused: _focus.hasFocus,
        caretOn: _caretOn,
        marks: _marks(),
        showRangeCaret: _precise(_kind),
      ),
    );
    editor = ScrollConfiguration.of(context)
        .buildScrollbar(context, editor, ScrollableDetails(direction: AxisDirection.down, controller: _scroll));
    editor = FloatPortal.layoutBuilder(controller: _overlay, overlayChildBuilder: _overlayChild, child: editor);
    editor = BrowserContextMenuGuard(
      child: TextSelectionGestureDetector(
        behavior: HitTestBehavior.translucent,
        onTapDown: _onTapDown,
        onSingleTapUp: _onSingleTapUp,
        onDoubleTapDown: _onDoubleTapDown,
        onTripleTapDown: _onTripleTapDown,
        onSingleLongTapStart: _onLongPressStart,
        onSingleLongTapMoveUpdate: _onLongPressMove,
        onSingleLongTapEnd: _onLongPressEnd,
        onDragSelectionStart: _onDragStart,
        onDragSelectionUpdate: _onDragUpdate,
        onDragSelectionEnd: _onDragEnd,
        onSecondaryTapDown: _onSecondaryTapDown,
        child: MouseRegion(cursor: SystemMouseCursors.text, child: editor),
      ),
    );
    editor = Semantics(
      container: true,
      textField: true,
      multiline: true,
      readOnly: widget.readOnly,
      focusable: true,
      focused: _focus.hasFocus,
      label: widget.label,
      value: text.length > 200000 ? text.substring(0, 200000) : text,
      onTap: _requestFocus,
      onSetSelection: (selection) => _controller.select(selection),
      onCopy: selection.isCollapsed ? null : () => unawaited(_cutOrCopy()),
      onCut: selection.isCollapsed || widget.readOnly ? null : () => unawaited(_cutOrCopy(cut: true)),
      onPaste: widget.readOnly ? null : () => unawaited(_paste()),
      child: editor,
    );
    editor = TapRegion(
      groupId: _regionGroup,
      onTapOutside: (event) {
        if (_focus.hasFocus) _focus.unfocus();
      },
      child: Shortcuts(
        shortcuts: _shortcuts,
        child: Actions(
          actions: _actions,
          child: Focus(focusNode: _focus, includeSemantics: false, child: editor),
        ),
      ),
    );
    if (!_searchOpen) return editor;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: editor),
        CodeSearchPanel(
          query: _query,
          focusNode: _searchFocus,
          request: _searchRequest,
          readOnly: widget.readOnly,
          look: look,
          onQuery: (query) => setState(() => _query = query),
          onNext: () => _findStep(true),
          onPrevious: () => _findStep(false),
          onReplace: _replaceNext,
          onReplaceAll: _replaceAll,
          onClose: _closeSearch,
        ),
      ],
    );
  }
}
