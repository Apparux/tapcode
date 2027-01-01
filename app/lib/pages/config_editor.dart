// 一個設定檔的編輯器：佔一整頁，上面寫路徑與說明，一列狀態與「保存」「关闭」，底下是原文。存的時候檢查版本：在你編輯時
// 檔案被改過了（可能是 CLI 改的）就停下來問你要重新載入還是覆蓋保存；不自動保存。全域的（設定 → Agent）與會話專案裡的
// （「管理会话」的权限與设置文件）都用它，讀寫換成各自的。對應 web/src/AgentNative.tsx 的 ConfigEditorSheet 與
// web/src/FileEditor.tsx（樣式照 fileEditor.css）。原文用程式碼編輯器（ui/code_editor.dart，網頁端的 CodeMirror：行號、上色、
// 搜尋…），語言照檔名選（logic/editor_language.dart）。換行照原檔：有 `\r\n` 的檔編輯時換成 `\n`、存回去時換回來
// （CodeMirror 的 lineSeparator）。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../logic/agent_files.dart';
import '../logic/code_search.dart';
import '../logic/editor_language.dart';
import '../state/client_update.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart' show DocScroll;
import '../ui/code_editor.dart';
import '../ui/code_editor_view.dart' show CodeLook, RenderCodeEditor;
import '../ui/code_search_panel.dart';
import '../ui/controls.dart';
import '../ui/float_portal.dart' show RouteBackScope;
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/press_fill.dart';
import '../ui/sheet.dart';
import '../ui/ui_scale.dart';

/// 供外層（如右側欄 Inspector 或 FilePreview）查詢未保存狀態、攔截離開與觸發查找。
class ConfigEditorController extends ChangeNotifier {
  _ConfigEditorState? _state;

  bool get isDirty => _state?._dirty ?? false;
  bool get hasSaved => _state?._saved ?? false;

  void _attach(_ConfigEditorState state) {
    _state = state;
  }

  void _detach(_ConfigEditorState state) {
    if (identical(_state, state)) {
      _state = null;
    }
  }

  void _notify() => notifyListeners();

  /// 存在未保存修改時彈出確認層；確認離開或無修改時傳回 true。
  Future<bool> confirmLeave() async {
    final state = _state;
    if (state == null || !state._dirty) return true;
    return state._confirm('尚有未保存的修改，确定不保存并离开？', '离开');
  }

  /// 嘗試關閉編輯器（有未保存修改時先彈確認）。
  Future<void> requestClose() async {
    final state = _state;
    if (state == null) return;
    await state._close();
  }

  /// 切換查找與替換面板。
  void toggleSearch() => _state?._toggleSearch();
}

/// 打開一個設定檔的編輯器：[load] 讀原文與版本，[save] 存回去（版本不對丟 409，`force` 時照樣蓋過去）。收起之後
/// 傳回存過沒有。
Future<bool> showConfigEditor(
  BuildContext context, {
  required AgentFile file,
  required Future<AgentFileOpened> Function() load,
  required Future<String> Function(String content, String etag, bool force) save,
}) async {
  final saved = await showSheet<bool>(
    context,
    title: file.label,
    wide: true,
    builder: (context) => ConfigEditor(file: file, load: load, save: save),
  );
  return saved ?? false;
}

/// 會話專案裡的設定檔怎麼讀、怎麼存（`/sessions/{id}/settings/{file}`）。
({Future<AgentFileOpened> Function() load, Future<String> Function(String, String, bool) save}) sessionFileIo(
  Api api,
  String session,
  String file,
) => (
  load: () async => AgentFileOpened.fromJson(await api.get<Map<String, dynamic>>(sessionSettingsPath(session, file))),
  save: (content, etag, force) async {
    final result = await api.put<Map<String, dynamic>>(sessionSettingsPath(session, file), {
      'content': content,
      'etag': etag,
      'force': force,
    });
    return result['etag'] is String ? result['etag'] as String : '';
  },
);

class ConfigEditor extends StatefulWidget {
  const ConfigEditor({
    super.key,
    required this.file,
    required this.load,
    required this.save,
    this.onClose,
    this.header = true,
    this.readonly = false,
    this.languageName,
    this.controller,
    this.popScope = true,
    this.showClose,
    this.initialLine,
  });

  /// 打開後自動將游標移至第幾行（1-based）並捲動到可見範圍。
  final int? initialLine;

  /// 照哪個名稱選上色的語言（右側欄的檔案是專案裡的路徑，跟網頁端一樣）；沒給時照檔名與設定檔的格式。
  final String? languageName;

  /// 收起（「关闭」，傳回存過沒有）：畫在別處的（右側欄「文件」的預覽裡）自己換回預覽；沒給時收起這一頁。
  final ValueChanged<bool>? onClose;

  /// 上面一列寫路徑與說明（右側欄的預覽裡，路徑已經寫在標題列，不寫）。
  final bool header;

  /// 唯讀的檔（後端說的）：寫「只读文件」，不能改、不能存。
  final bool readonly;

  /// 供外層查詢未保存狀態與觸發離開確認。
  final ConfigEditorController? controller;

  /// 是否自行註冊 [PopScope] 攔截返回；由外層（如 Inspector）統一處理分層返回時設為 false。
  final bool popScope;

  /// 工具列是否顯示「关闭」按鈕；預設隨 [header]（嵌入 Inspector／PageSheet 時由頂欄統一返回，不重複顯示）。
  final bool? showClose;

  final AgentFile file;
  final Future<AgentFileOpened> Function() load;
  final Future<String> Function(String content, String etag, bool force) save;

  @override
  State<ConfigEditor> createState() => _ConfigEditorState();
}

enum _Save { idle, saving, saved }

class _ConfigEditorState extends State<ConfigEditor> {
  final _code = CodeEditorController();
  final _focus = FocusNode();
  final _editorKey = GlobalKey();
  final _searchFocus = FocusNode(debugLabel: 'ConfigEditor search');
  var _searchOpen = false;
  var _query = const CodeQuery();
  var _searchRequest = 0;

  /// 原檔用 `\r\n` 換行（編輯時是 `\n`，存回去時換回來）。
  var _crlf = false;

  /// 讀進來（或存好）時編輯器裡的字：跟它不一樣就是有未保存的修改。
  var _clean = '';
  AgentFileOpened? _opened;
  String? _error;
  var _dirty = false;
  var _save = _Save.idle;

  /// 存過了（收起時告訴打開它的那一頁重讀）。
  var _saved = false;

  /// 在你編輯時檔案被改過了。
  var _conflict = false;
  var _etag = '';

  @override
  void initState() {
    super.initState();
    widget.controller?._attach(this);
    _code.addListener(_onCodeChanged);
    // 有還沒保存的修改時，部署了新版也不自己重新載入（網頁版，網頁端 FileEditor.tsx 的 holdReload）。
    ClientUpdate.instance.holdWhile(this, () => _dirty);
    unawaited(_load());
  }

  @override
  void didUpdateWidget(ConfigEditor old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller?._detach(this);
      widget.controller?._attach(this);
    }
    if (widget.initialLine != old.initialLine &&
        widget.initialLine != null &&
        widget.initialLine! > 0 &&
        _opened != null &&
        _code.doc.lineCount > 0) {
      final lineIdx = (widget.initialLine! - 1).clamp(0, _code.doc.lineCount - 1);
      final offset = _code.doc.lineStart(lineIdx);
      _code.select(TextSelection.collapsed(offset: offset));
      _scrollEditorTo(offset);
    }
  }

  @override
  void dispose() {
    widget.controller?._detach(this);
    _code.removeListener(_onCodeChanged);
    ClientUpdate.instance.release(this);
    _code.dispose();
    _focus.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _onCodeChanged() {
    if (_opened == null) return;
    final nextDirty = _code.text != _clean;
    if (nextDirty != _dirty) {
      setState(() {
        _dirty = nextDirty;
        if (nextDirty) _save = _Save.idle;
      });
      widget.controller?._notify();
    }
  }

  Future<void> _load() async {
    setState(() {
      _error = null;
      _opened = null;
    });
    try {
      final file = await widget.load();
      if (!mounted) return;
      _etag = file.etag;
      _crlf = file.content.contains('\r\n');
      // CodeMirror 沒設換行時 `\r`、`\r\n`、`\n` 都算換行，存回去是 `\n`。
      _clean = _crlf ? file.content.replaceAll('\r\n', '\n') : file.content.replaceAll('\r', '\n');
      _code.text = _clean;
      int? jumpOffset;
      final targetLine = widget.initialLine;
      if (targetLine != null && targetLine > 0 && _code.doc.lineCount > 0) {
        final lineIdx = (targetLine - 1).clamp(0, _code.doc.lineCount - 1);
        jumpOffset = _code.doc.lineStart(lineIdx);
        _code.select(TextSelection.collapsed(offset: jumpOffset));
      }
      setState(() {
        _opened = file;
        _dirty = false;
        _conflict = false;
      });
      widget.controller?._notify();
      _focus.requestFocus();
      if (jumpOffset != null) _scrollEditorTo(jumpOffset);
    } on Object catch (failure) {
      if (mounted) setState(() => _error = failure is ApiError ? failure.message : '读取文件失败');
    }
  }

  Future<void> _write({bool force = false}) async {
    if (_opened == null) return;
    setState(() => _save = _Save.saving);
    try {
      final text = _code.text;
      final content = _crlf ? text.replaceAll('\n', '\r\n') : text;
      _etag = await widget.save(content, _etag, force);
      if (!mounted) return;
      _clean = text;
      setState(() {
        _opened = _opened!.saved(content, _etag);
        _dirty = false;
        _conflict = false;
        _saved = true;
        _save = _Save.saved;
      });
      widget.controller?._notify();
    } on ApiError catch (failure) {
      if (!mounted) return;
      setState(() {
        _save = _Save.idle;
        if (failure.status == 409) {
          _conflict = true;
        } else {
          _error = failure.message;
        }
      });
    }
  }

  /// 還有沒保存的修改時先問，統一走共用 [showSheet] 確認層。
  Future<bool> _confirm(String text, String action) async {
    final result = await showSheet<bool>(
      context,
      title: '确认操作',
      builder: (context) {
        final c = TapTheme.colorsOf(context);
        final k = cssPx(context);
        return DocScroll(
          top: 14,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 16 * k,
              children: [
                Text(text, style: TapText.sans(12.5357, height: 19.5, color: c.fg2)),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  spacing: 8 * k,
                  children: [
                    TapButton(label: '取消', onPressed: () => Navigator.of(context).pop(false)),
                    TapButton(label: action, danger: true, onPressed: () => Navigator.of(context).pop(true)),
                  ],
                ),
              ],
            ),
          ],
        );
      },
    );
    return result ?? false;
  }

  Future<void> _close() async {
    if (_dirty && !await _confirm('尚有未保存的修改，确定不保存并离开？', '离开')) return;
    if (!mounted) return;
    if (widget.onClose case final onClose?) {
      onClose(_saved);
    } else {
      Navigator.of(context).pop(_saved);
    }
  }

  void _toggleSearch() {
    if (_searchOpen) {
      _closeSearch();
      return;
    }
    final selected = _code.selection;
    final text = selected.isCollapsed || selected.end - selected.start > 100
        ? ''
        : selected.textInside(_code.text).replaceAll('\n', r'\n');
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

  TextRange _selectionRange() {
    final sel = _code.selection;
    return sel.isValid ? TextRange(start: sel.start, end: sel.end) : const TextRange.collapsed(0);
  }

  void _scrollEditorTo(int offset) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final root = _editorKey.currentContext;
      if (root == null) return;
      ScrollableState? scrollable;
      RenderCodeEditor? render;
      void visit(Element element) {
        if (scrollable == null && element is StatefulElement && element.state is ScrollableState) {
          scrollable = element.state as ScrollableState;
        }
        if (render == null && element.renderObject is RenderCodeEditor) {
          render = element.renderObject as RenderCodeEditor;
        }
        if (scrollable != null && render != null) return;
        element.visitChildren(visit);
      }

      root.visitChildElements(visit);
      final editorRender = render;
      final pos = scrollable?.position;
      if (editorRender == null || !editorRender.hasSize || pos == null || !pos.hasContentDimensions) return;
      final caret = editorRender.caretRect(TextPosition(offset: offset));
      final margin = 5 * cssPx(context);
      var target = pos.pixels;
      if (caret.top < margin) {
        target += caret.top - margin;
      } else if (caret.bottom > editorRender.size.height - margin) {
        target += caret.bottom - (editorRender.size.height - margin);
      }
      target = target.clamp(0.0, pos.maxScrollExtent);
      if (target != pos.pixels) pos.jumpTo(target);
    });
  }

  void _findStep(bool forward) {
    if (!_query.valid) return;
    final text = _code.text;
    final found = forward ? _query.next(text, _selectionRange()) : _query.previous(text, _selectionRange());
    if (found == null) return;
    _code.select(TextSelection(baseOffset: found.start, extentOffset: found.end));
    _scrollEditorTo(found.start);
  }

  void _replaceNext() {
    if (widget.readonly || !_query.valid) return;
    final text = _code.text;
    final selection = _code.selection;
    final start = selection.isValid ? selection.start : 0;
    final match = _query.next(text, TextRange.collapsed(start));
    final at = match ?? _query.matches(text, from: start, limit: 1).firstOrNull;
    if (at == null) return;
    if (selection.isValid && at.start == selection.start && at.end == selection.end) {
      final replacement = _query.replacementFor(text, at);
      _code.replace(at.start, at.end, replacement, kind: 'replace');
      _code.sealHistory();
      final next = _query.next(_code.text, TextRange.collapsed(at.start + replacement.length));
      if (next != null) {
        _code.select(TextSelection(baseOffset: next.start, extentOffset: next.end));
        _scrollEditorTo(next.start);
      }
    } else {
      _code.select(TextSelection(baseOffset: at.start, extentOffset: at.end));
      _scrollEditorTo(at.start);
    }
  }

  void _replaceAll() {
    if (widget.readonly || !_query.valid) return;
    final text = _code.text;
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
    _code.replace(0, text.length, out.toString(), selection: _code.selection, kind: 'replace');
    _code.sealHistory();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final opened = _opened;
    final showClose = widget.showClose ?? widget.header;
    final state = widget.readonly
        ? '只读文件'
        : _save == _Save.saving
        ? '正在保存…'
        : _dirty
        ? '有未保存的修改'
        : _save == _Save.saved
        ? '已保存'
        : '编辑中';
    final small = TapText.sans(11.6071, height: 17.4107, color: c.fg);
    final codeSize = touch ? 16.0 : 12.5 * k;
    final editorBody = CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyS, meta: true): () => unawaited(_write()),
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): () => unawaited(_write()),
      },
      child: Padding(
        padding: widget.header
            ? EdgeInsets.fromLTRB(20 * k, 0, 20 * k, 20 * k + MediaQuery.paddingOf(context).bottom)
            // 右側欄的預覽裡（`.files-preview`）：上 8、左右 14、下 16。
            : EdgeInsets.fromLTRB(14 * k, 8 * k, 14 * k, 16 * k + MediaQuery.paddingOf(context).bottom),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 路徑與說明（`.native-editor-path`）。
            if (widget.header)
              Padding(
                padding: EdgeInsets.only(top: 10 * k, bottom: 8 * k),
                child: Wrap(
                  spacing: 10 * k,
                  runSpacing: 2 * k,
                  children: [
                    Text(widget.file.path, style: TapText.mono(11.1429, height: 16.7143, color: c.mutedFg)),
                    if (widget.file.note.isNotEmpty)
                      Text(widget.file.note, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                  ],
                ),
              ),
            // 一列狀態與按鈕（`.file-editor-bar`）：嵌入 Inspector／PageSheet 時由頂欄統一返回，工具列專注狀態、查找與保存。
            Row(
              spacing: 6 * k,
              children: [
                Expanded(
                  child: Semantics(
                    liveRegion: true,
                    child: Text(state, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                  ),
                ),
                TapButton(
                  label: '查找',
                  icon: TapIcon.search,
                  iconSize: 14 * k,
                  gap: 5 * k,
                  small: true,
                  on: _searchOpen,
                  onPressed: opened == null ? null : _toggleSearch,
                ),
                TapButton(
                  label: '保存',
                  icon: TapIcon.save,
                  iconSize: 14 * k,
                  gap: 6 * k,
                  small: true,
                  primary: true,
                  spin: _save == _Save.saving,
                  onPressed: opened == null || widget.readonly || !_dirty || _save == _Save.saving
                      ? null
                      : () => unawaited(_write()),
                ),
                if (showClose)
                  TapButton(
                    label: '关闭',
                    icon: TapIcon.x,
                    iconSize: 14 * k,
                    gap: 6 * k,
                    small: true,
                    onPressed: () => unawaited(_close()),
                  ),
              ],
            ),
            if (_conflict)
              _Conflict(
                text: '文件在编辑期间已被修改（可能由 CLI 更改）。',
                actions: [
                  TapTextButton(
                    label: '重新载入',
                    size: 11.6071,
                    height: 24,
                    onPressed: () async {
                      if (!_dirty || await _confirm('重新载入会丢弃当前修改，确定继续？', '重新载入')) unawaited(_load());
                    },
                  ),
                  _DangerText(label: '覆盖保存', onTap: () => unawaited(_write(force: true))),
                ],
                style: small,
              ),
            if (_error != null) _Conflict(text: _error!, actions: const [], style: small),
            if (opened == null && _error == null)
              Padding(
                padding: EdgeInsets.only(top: 8 * k),
                child: Row(
                  spacing: 6 * k,
                  children: [
                    Spinner(size: 15 * k, color: c.mutedFg),
                    Text('正在读取文件…', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
                  ],
                ),
              ),
            SizedBox(height: 8 * k),
            // 原文（`.file-editor-code`）：按可用高度彈性縮放，避免矮屏鍵盤態溢出。
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: c.codeBg,
                  border: Border.all(color: c.codeBorder, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                ),
                padding: EdgeInsets.all(k),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd, 1) * k),
                  child: opened == null
                      ? const SizedBox()
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              child: CodeEditor(
                                key: _editorKey,
                                controller: _code,
                                focusNode: _focus,
                                readOnly: widget.readonly,
                                label: widget.file.label,
                                language: editorLanguageOf(
                                  widget.languageName ?? widget.file.label,
                                  format: widget.file.format,
                                ),
                                onSave: () {
                                  if (!widget.readonly && _save != _Save.saving) unawaited(_write());
                                },
                              ),
                            ),
                            if (_searchOpen)
                              CodeSearchPanel(
                                query: _query,
                                focusNode: _searchFocus,
                                request: _searchRequest,
                                readOnly: widget.readonly,
                                look: CodeLook(
                                  style: TapText.mono(codeSize, height: codeSize * 1.6, color: c.codeFg),
                                  k: k,
                                  colors: c,
                                ),
                                onQuery: (query) => setState(() => _query = query),
                                onNext: () => _findStep(true),
                                onPrevious: () => _findStep(false),
                                onReplace: _replaceNext,
                                onReplaceAll: _replaceAll,
                                onClose: _closeSearch,
                              ),
                          ],
                        ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    if (!widget.popScope) return editorBody;
    return RouteBackScope(active: _dirty, allPlatforms: true, onPop: () => unawaited(_close()), child: editorBody);
  }
}

/// 衝突、錯誤那一塊（`.file-editor-conflict`）：淡黃的底、警告色混框色的框，前面 14 的三角形。
class _Conflict extends StatelessWidget {
  const _Conflict({required this.text, required this.actions, required this.style});

  final String text;
  final List<Widget> actions;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      liveRegion: true,
      child: Container(
        margin: EdgeInsets.only(top: 8 * k),
        padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: 10 * k),
        decoration: BoxDecoration(
          color: c.warningSoft,
          border: Border.all(color: mix(c.warning, 0.45, c.border), width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: Wrap(
          spacing: 10 * k,
          runSpacing: 6 * k,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 10 * k,
              children: [
                TapIconView(TapIcon.triangleAlert, size: 14 * k, color: c.fg),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width - 120 * k),
                  child: Text(text, style: style),
                ),
              ],
            ),
            ...actions,
          ],
        ),
      ),
    );
  }
}

/// 「覆盖保存」（`.text-button.is-danger`）：會丟掉別人剛寫進去的內容，紅字；按著時是共用文字按鈕的品牌色薄染
/// （`.text-button:active`）。
class _DangerText extends StatelessWidget {
  const _DangerText({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Semantics(
      container: true,
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: PressFill(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(
            label,
            style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.destructive),
          ),
        ),
      ),
    );
  }
}
