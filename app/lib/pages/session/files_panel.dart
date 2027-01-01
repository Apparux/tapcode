// 右側欄的「文件」。對應 web/src/FilesPanel.tsx、Preview.tsx 的 FilePreview 與 inspector.css 的 .files-*、.tree-*、preview.css
// 的 .preview-*：上段是這段對話的成品（圖片、網頁、PDF、Markdown、計畫），下段是專案的檔案樹與搜尋（後端列出整份清單，
// 搜尋在本機做）。點檔案在面板裡預覽：先向後端換一個預覽網址（POST /sessions/{id}/preview），再讀它的內容。
// 文字檔可以「编辑」（FileEditor.tsx，沿用設定檔的編輯器 config_editor.dart：程式碼編輯器，行號、上色照路徑選語言）。連上的其他
// 伺服器的檔案，預覽網址換成經本機轉過去的（網頁端的 previewUrl）。
// 網頁與 PDF 放在框裡（網頁端的 iframe；ui/web_frame.dart：iOS、macOS 是 WKWebView，網頁版是 iframe），撐滿可視高度、由框自己
// 捲動與縮放；框裡換網址照網頁端的沙盒（logic/file_preview.dart）。沒有框的平台、網頁版的瀏覽器顯示不了 PDF 時寫明不能預覽，
// 底下一顆「在新窗口打开」交給系統的瀏覽器。網頁在會話執行中時，上面一列多一顆「标注」（全屏打開 HTML 檔的標注，見
// file_annotator.dart）。
// 上面一列的「下载」存下檔案原本的位元組（不是畫出來的樣子，網頁端沒有這顆）：向後端換一個下載用的網址（`download: true`），
// 交給平台（platform/file_download.dart）：網頁版是瀏覽器的下載，iPhone 打開系統的分享面板，Mac 存進「下载」。檔案超過預覽
// 的上限（20 MB）預覽不了，仍可以下載。
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/rendering.dart' show Selectable, SelectedContent;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart' show Clipboard, ClipboardData, SystemMouseCursors, TextInputAction;
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart' show SvgPicture;
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../api/api.dart' show ApiError;
import '../../api/models.dart' show Json;
import '../../api/transport.dart' show TransportError;
import '../../logic/agent_files.dart' show AgentFile, AgentFileOpened;
import '../../logic/code_language.dart';
import '../../logic/file_preview.dart';
import '../../logic/files.dart';
import '../../logic/format.dart' show clock;
import '../../logic/inspector.dart';
import '../../logic/md_preview.dart';
import '../../platform/file_download.dart';
import '../../platform/open_url.dart';
import '../../platform/platform.dart' show isWebApp;
import '../../state/git_feed.dart' show GitFeed;
import '../../state/workspace.dart';
import '../../ui/cursor_blink.dart';
import '../config_editor.dart';
import '../../theme/theme.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart' show FormError, Spinner, TapButton, TapTextButton, TouchHitPad, mix;
import '../../ui/float_portal.dart' show RouteBackScope;
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/key_focus.dart';
import '../../ui/icon.dart';
import '../../ui/tap_select.dart' show TapFieldFrame;
import '../../ui/image_size.dart' show imageSizeOf, isSvg, svgNaturalSize, svgSizeOf;
import '../../ui/image_viewer.dart' show Checkerboard, showImageViewer;
import '../../ui/markdown.dart';
import '../../ui/markdown_plugins.dart';
import '../../ui/page_sheet.dart';
import '../../ui/pull_up.dart';
import '../../ui/toast.dart' show showToast;
import '../../ui/ui_scale.dart';
import '../../ui/web_frame.dart';
import '../../platform/text_input.dart';
import 'inspector_parts.dart';
import 'md_preview_image.dart' show MdPreviewImage, MdPreviewImagePool, markMdPreviewImagesStale;

/// 一次最多畫出幾列（展開很大的目錄、搜尋結果）；更多的用搜尋找。
const _rowLimit = 300;

/// 超過這個行數的文字檔改用 SliverList.builder 虛擬化渲染，避免超大檔卡頓。
const _sliverLineThreshold = 1200;

/// 檔案預覽與內嵌編輯狀態的控制柄（供右側欄分層返回、標題同步與離開確認使用）。
class FilePreviewController extends ChangeNotifier {
  _FilePreviewState? _state;
  bool Function()? _canPopExternal;
  VoidCallback? _popExternal;

  /// 目前預覽的檔案路徑（可能因文件內連結跳轉而不同於初始路徑）。
  String? get currentPath => _state?._resolvedPath;

  /// 目前是否處於檔案編輯模式。
  bool get editing => _state?._editing ?? false;

  /// 編輯模式下是否有尚未保存的變更。
  bool get dirty => _state?._editorController.isDirty ?? false;

  /// 是否有可返回的預覽跳轉歷史（含從計畫頁跳出的返回）。
  bool get canPop => (_state?._canPop ?? false) || (_canPopExternal?.call() ?? false);

  /// 若編輯器有未保存變更則彈出離開確認；無未保存變更或使用者選擇捨棄時傳回 true。
  Future<bool> confirmLeave() => _state?._confirmLeave() ?? Future.value(true);

  /// 結束編輯模式回到預覽（有未保存變更時先確認）。已離開時傳回 true。
  Future<bool> exitEditing() => _state?._exitEditing() ?? Future.value(true);

  /// 返回上一層預覽檔案（或回到原計畫頁）；沒有可返回歷史時傳回 false。
  Future<bool> popHistory() async {
    final state = _state;
    if (state != null && state._canPop) {
      return state._popHistory();
    }
    if (_canPopExternal?.call() ?? false) {
      if (state != null && !await state._confirmLeave()) return false;
      _popExternal?.call();
      return true;
    }
    return false;
  }

  /// 依序分層返回：編輯模式 → 預覽歷史；均不適用時傳回 false 交由外層處理。
  Future<bool> stepBack() async {
    if (editing) {
      await exitEditing();
      return true;
    }
    if (canPop) {
      await popHistory();
      return true;
    }
    return false;
  }

  /// 在背景重讀目前 Markdown 預覽裡的本機圖片（不重建 Markdown、不退回佔位；連續變動合併）。
  void revalidateImages({bool immediate = false}) => _state?._revalidateImages(immediate: immediate);

  void _setExternalPop(bool Function()? canPop, VoidCallback? onPop) {
    _canPopExternal = canPop;
    _popExternal = onPop;
  }

  void _attach(_FilePreviewState state) {
    _state = state;
  }

  void _detach(_FilePreviewState state) {
    if (_state == state) _state = null;
  }

  void _notify() => notifyListeners();
}

sealed class _PreviewProbeResult {
  const _PreviewProbeResult();
}

class _ProbeFile extends _PreviewProbeResult {
  const _ProbeFile(this.path, this.link);

  final String path;
  final Json link;
}

class _ProbeFileTooLarge extends _PreviewProbeResult {
  const _ProbeFileTooLarge(this.path, this.message);

  final String path;
  final String message;
}

class _ProbeDirectory extends _PreviewProbeResult {
  const _ProbeDirectory(this.path);

  final String path;
}

class _ProbeNotFound extends _PreviewProbeResult {
  const _ProbeNotFound();
}

class _ProbeError extends _PreviewProbeResult {
  const _ProbeError(this.message);

  final String message;
}

Future<_PreviewProbeResult> _probePreviewLink(ServerSpace space, String session, List<String> candidates) async {
  if (session.isEmpty) return const _ProbeError('请先启动团队成员后再预览文件内容');
  Object? lastError;
  var allNotFound = true;
  for (final candidate in candidates) {
    try {
      final link = await space.api.post<Json>('/sessions/${Uri.encodeComponent(session)}/preview', {'path': candidate});
      return _ProbeFile(candidate, link);
    } catch (error) {
      if (isPreviewDirectoryError(error)) {
        return _ProbeDirectory(candidate);
      }
      if (error is ApiError && error.status == 413) {
        return _ProbeFileTooLarge(candidate, error.message);
      }
      if (isPreviewNotFoundError(error)) {
        lastError = error;
        continue;
      }
      allNotFound = false;
      lastError = error;
      break;
    }
  }
  if (allNotFound && lastError != null) return const _ProbeNotFound();
  final message = lastError is TransportError && lastError.code.isNotEmpty ? lastError.message : '$lastError';
  return _ProbeError(message);
}

/// 統一解析檔案路徑與目標行號區間：優先採用明確傳入的 [initialLine]/[endLine]，未提供時再嘗試解析路徑尾端的 `:line` / `#Lline`。
({String path, int? line, int? endLine}) _resolveFileTarget(String raw, int? initialLine, int? endLine) {
  if (initialLine != null) {
    final start = initialLine > 0 ? initialLine : null;
    final end = start != null && endLine != null && endLine >= start ? endLine : null;
    return (path: raw.trim(), line: start, endLine: end);
  }
  final parsed = parsePreviewTarget(raw);
  final start = parsed.line;
  final end = start != null && endLine != null && endLine >= start ? endLine : parsed.endLine;
  return (path: parsed.path.isEmpty ? raw.trim() : parsed.path, line: start, endLine: end);
}

TapIcon _iconOf(String path) => switch (fileKind(path)) {
  FileKind.image => TapIcon.fileImage,
  FileKind.html => TapIcon.appWindow,
  FileKind.pdf || FileKind.markdown || FileKind.text => TapIcon.fileText,
  FileKind.code => TapIcon.fileCode,
  FileKind.other => TapIcon.file,
};

const _maxListings = 8;

/// 專案的檔案清單（依專案與會話記在記憶體裡，30 秒內不重讀，最多保留最近使用的 8 份）。
final _listings = <String, ({int at, List<String> files, bool truncated})>{};

void _putListing(String key, ({int at, List<String> files, bool truncated}) value) {
  _listings.remove(key);
  _listings[key] = value;
  while (_listings.length > _maxListings) {
    _listings.remove(_listings.keys.first);
  }
}

/// 目前檔案清單快取的項目數與路徑總數。
({int entries, int paths}) filesListingCacheStats() {
  var paths = 0;
  for (final entry in _listings.values) {
    paths += entry.files.length;
  }
  return (entries: _listings.length, paths: paths);
}

/// 清空記住的檔案清單快取。
void clearFilesListingCache() => _listings.clear();

/// 測試用：清掉記住的檔案清單。合併跑的測試（tool/test_all_group.dart）每個檔開始前清：前一個檔用同樣的專案與會話讀過
/// 別的清單時，30 秒內這個檔會畫成那一份。
@visibleForTesting
void clearFileListings() => clearFilesListingCache();

class FilesPanel extends StatefulWidget {
  const FilesPanel({
    super.key,
    required this.space,
    required this.session,
    required this.projectId,
    required this.projectName,
    required this.files,
    required this.view,
    required this.sheet,
    required this.onView,
    this.onAnnotate,
    this.git,
    this.initialLine,
    this.endLine,
    this.startEditing = false,
    this.editToken = 0,
    this.previewController,
    this.onBack,
    this.backLabel,
    this.directEditBack = false,
    this.readOnly = false,
  });

  final ServerSpace space;
  final String session;
  final String projectId;
  final String? projectName;

  /// 網頁的「标注」（見 file_annotator.dart）；會話結束了沒有輸入卡，不給。
  final ValueChanged<String>? onAnnotate;

  /// 工作目錄的 git 動態：revision 變化時自動刷新檔案樹清單。
  final GitFeed? git;

  /// 預覽檔案時的目標起始行（1-based）；可選。
  final int? initialLine;

  /// 預覽檔案時的目標結束行（1-based，包含）；可選。
  final int? endLine;

  /// 打開檔案時直接進入編輯模式（例如從「改动」點「编辑文件」或剛新建檔案）。
  final bool startEditing;

  /// 觸發進入編輯模式的序號（已在看同一檔案預覽時再次要求直接編輯也能立即切換）。
  final int editToken;

  /// 外部提供的預覽與編輯控制柄（供 Inspector 統籌分層返回與未保存保護）。
  final FilePreviewController? previewController;

  /// 覆蓋電腦版預覽頂列的返回動作（例如從 Diff 點「查看整个文件」進入時回到原 Diff）。
  final VoidCallback? onBack;

  /// 覆蓋電腦版預覽頂列返回按鈕的無障礙標籤。
  final String? backLabel;

  /// 從「改动」直接點「编辑文件」進入時為 true：編輯模式下點返回直接回到原 Diff，不中停於唯讀預覽。
  final bool directEditBack;

  /// 非輸入控制端唯讀模式時隱藏「新建文件」。
  final bool readOnly;

  /// 這段對話的檔案；讀不到對話紀錄時是 null。
  final SessionFiles? files;
  final InspectorView view;
  final bool sheet;
  final ValueChanged<InspectorView Function(InspectorView view)> onView;

  @override
  State<FilesPanel> createState() => _FilesPanelState();
}

class _FilesPanelState extends State<FilesPanel> {
  late final _query = TextEditingController(text: widget.view.query);
  final _focus = FocusNode(debugLabel: 'files-search');
  final _newFileCtrl = TextEditingController();
  final _newFileFocus = FocusNode(debugLabel: 'files-new-file');
  var _creatingFile = false;
  var _newFileBusy = false;
  String? _newFileError;
  String? _createdEditPath;
  var _localEditToken = 0;
  late final _scroll = ScrollController(initialScrollOffset: recallScroll(widget.session, 'files'));
  final _localPreview = FilePreviewController();
  ({List<String> files, bool truncated})? _listing;
  String? _error;
  var _loading = false;
  var _loadSeq = 0;
  int? _gitRevision;
  String? _highlightedFolder;
  GlobalKey? _highlightKey;
  ({String planKey, double scrollOffset})? _planBack;
  ({String path, int? line, int? endLine, String? anchor, Json? preloaded})? _planJump;
  double? _pendingPlanScroll;

  String get _key => '${widget.projectId}\n${widget.session}';
  FilePreviewController get _preview => widget.previewController ?? _localPreview;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocusChanged);
    _newFileFocus.addListener(_onFocusChanged);
    _scroll.addListener(() {
      if (_scroll.hasClients && widget.view.file == null) rememberScroll(widget.session, 'files', _scroll.offset);
    });
    _preview.addListener(_onPreviewChanged);
    _preview._setExternalPop(() => _planBack != null, _returnToPlan);
    _attachGit(widget.git);
    _load();
  }

  @override
  void didUpdateWidget(FilesPanel old) {
    super.didUpdateWidget(old);
    if (old.previewController != widget.previewController) {
      final prev = old.previewController ?? _localPreview;
      prev.removeListener(_onPreviewChanged);
      prev._setExternalPop(null, null);
      _preview.addListener(_onPreviewChanged);
      _preview._setExternalPop(() => _planBack != null, _returnToPlan);
    }
    if (old.git != widget.git) {
      _detachGit(old.git);
      _attachGit(widget.git);
    }
    if (old.projectId != widget.projectId || old.session != widget.session) {
      unawaited(_load());
    }
    if (old.view.file != widget.view.file) {
      final file = widget.view.file;
      if (file == null || file.isPlan || file.path != _createdEditPath) {
        _createdEditPath = null;
      }
      if (file == null || file.isPlan || (_planJump != null && file.path != _planJump!.path)) {
        _planBack = null;
        _planJump = null;
      }
    }
    if (old.view.query != widget.view.query && _query.text != widget.view.query) {
      _query.value = TextEditingValue(
        text: widget.view.query,
        selection: TextSelection.collapsed(offset: widget.view.query.length),
      );
    }
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  void _onPreviewChanged() {
    if (mounted) setState(() {});
  }

  void _attachGit(GitFeed? git) {
    _gitRevision = git?.revision;
    git?.addListener(_onGitChanged);
  }

  void _detachGit(GitFeed? git) {
    git?.removeListener(_onGitChanged);
  }

  void _onGitChanged() {
    final rev = widget.git?.revision;
    if (rev == null || rev == _gitRevision) return;
    _gitRevision = rev;
    markMdPreviewImagesStale(widget.space, widget.session);
    _preview.revalidateImages();
    unawaited(_load(force: true));
  }

  @override
  void dispose() {
    _detachGit(widget.git);
    _preview._setExternalPop(null, null);
    _preview.removeListener(_onPreviewChanged);
    _localPreview.dispose();
    _query.dispose();
    _newFileCtrl.dispose();
    _newFileFocus
      ..removeListener(_onFocusChanged)
      ..dispose();
    _focus.removeListener(_onFocusChanged);
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load({bool force = false}) async {
    final key = _key;
    final cached = _listings.remove(key);
    final now = DateTime.now().millisecondsSinceEpoch;
    if (cached != null) {
      _listings[key] = cached;
      _listing = (files: cached.files, truncated: cached.truncated);
    }
    if (cached != null && !force && now - cached.at < 30000) return;
    final seq = ++_loadSeq;
    _loading = true;
    if (force && mounted) setState(() {});
    try {
      final query = widget.session.isEmpty ? '' : '?session=${Uri.encodeQueryComponent(widget.session)}';
      final json = await widget.space.api.get<Json>('/projects/${Uri.encodeComponent(widget.projectId)}/files$query');
      final files = [
        for (final item in json['files'] as List? ?? const [])
          if (item is String) item,
      ];
      _putListing(key, (at: now, files: files, truncated: json['truncated'] == true));
      if (mounted && seq == _loadSeq) {
        setState(() {
          _listing = (files: files, truncated: json['truncated'] == true);
          _error = null;
        });
      }
    } catch (error) {
      if (mounted && seq == _loadSeq) setState(() => _error = '$error');
    } finally {
      if (mounted && seq == _loadSeq) setState(() => _loading = false);
    }
  }

  void _open(String path) {
    _highlightedFolder = null;
    _highlightKey = null;
    widget.onView((view) => view.patch(file: FileTarget.file(path)));
  }

  void _openFromPlan(
    String planKey, {
    required String path,
    int? line,
    int? endLine,
    String? anchor,
    Json? preloaded,
    required double planScroll,
  }) {
    setState(() {
      _planBack = (planKey: planKey, scrollOffset: planScroll);
      _planJump = (path: path, line: line, endLine: endLine, anchor: anchor, preloaded: preloaded);
    });
    _preview._notify();
    widget.onView((view) => view.patch(file: FileTarget.file(path)));
  }

  void _returnToPlan() {
    final back = _planBack;
    if (back == null) return;
    setState(() {
      _planBack = null;
      _planJump = null;
      _pendingPlanScroll = back.scrollOffset;
    });
    _preview._notify();
    widget.onView((view) => view.patch(file: FileTarget.plan(back.planKey)));
  }

  void _openFolder(String rawPath) {
    var normalized = rawPath.trim().replaceAll('\\', '/');
    while (normalized.startsWith('./')) {
      normalized = normalized.substring(2);
    }
    while (normalized.length > 1 && normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    if (normalized.isEmpty || normalized == '.') {
      setState(() {
        _planBack = null;
        _planJump = null;
        _highlightedFolder = null;
        _highlightKey = null;
      });
      widget.onView((view) => view.patch(file: null, query: ''));
      return;
    }
    final listing = _listing;
    if (listing != null) {
      final prefix = '$normalized/';
      final existsInTree = listing.files.any((f) => f.startsWith(prefix));
      if (!existsInTree) {
        showToast(context, '这是文件夹', note: normalized, close: '关闭提示');
        return;
      }
    }
    final ancestors = ancestorFolderPaths(normalized);
    final key = GlobalKey(debugLabel: 'folder-$normalized');
    setState(() {
      _planBack = null;
      _planJump = null;
      _highlightedFolder = normalized;
      _highlightKey = key;
    });
    widget.onView((view) {
      final nextOpen = <String>[
        ...view.open,
        for (final folder in ancestors)
          if (!view.open.contains(folder)) folder,
      ];
      return view.patch(file: null, query: '', open: nextOpen);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = key.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.25,
          duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 220),
          curve: tapEase,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final target = widget.view.file;
    final session = widget.files;
    if (target != null) {
      final plan = target.isPlan ? session?.plans.where((item) => item.key == target.key).firstOrNull : null;
      final resolved = target.isPlan ? null : _resolveFileTarget(target.path!, widget.initialLine, widget.endLine);
      final jump = !target.isPlan && _planJump?.path == resolved?.path ? _planJump : null;
      final activePath = target.isPlan ? null : (_preview.currentPath ?? resolved!.path);
      final shown = target.isPlan
          ? (
              name: plan?.title.isNotEmpty == true ? plan!.title : '计划',
              dir: '计划${plan?.at != null ? ' · ${clock(plan!.at!)}' : ''}',
            )
          : splitPath(activePath!);
      final editing = !target.isPlan && _preview.editing;
      final canPop = !target.isPlan && _preview.canPop;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!widget.sheet)
            Container(
              constraints: BoxConstraints(minHeight: 44 * k),
              padding: EdgeInsets.fromLTRB(10 * k, 0, 8 * k, 0),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: c.border, width: 1 * k),
                ),
              ),
              child: Row(
                children: [
                  TouchHitPad(
                    minWidth: 36,
                    minHeight: 36,
                    child: InspIconButton(
                      icon: TapIcon.arrowLeft,
                      label: editing && !(widget.directEditBack && widget.onBack != null)
                          ? '回到预览'
                          : (canPop ? '返回上一页' : (widget.backLabel ?? '回到文件列表')),
                      small: true,
                      size: 16,
                      onTap: () {
                        if (editing && widget.directEditBack && widget.onBack != null) {
                          widget.onBack!();
                        } else if (editing) {
                          unawaited(_preview.exitEditing());
                        } else if (canPop) {
                          unawaited(_preview.popHistory());
                        } else if (widget.onBack != null) {
                          widget.onBack!();
                        } else {
                          widget.onView((view) => view.patch(file: null));
                        }
                      },
                    ),
                  ),
                  SizedBox(width: 6 * k),
                  Expanded(
                    child: _NameDir(name: shown.name, dir: shown.dir),
                  ),
                ],
              ),
            ),
          Expanded(
            child: target.isPlan
                ? _PlanPreview(
                    key: ValueKey(target.key),
                    space: widget.space,
                    session: widget.session,
                    text: plan?.text ?? '',
                    restoreScrollOffset: _pendingPlanScroll,
                    onRestoredScroll: () => _pendingPlanScroll = null,
                    onOpenFile: (path, {line, endLine, anchor, preloaded, required scrollOffset}) => _openFromPlan(
                      target.key!,
                      path: path,
                      line: line,
                      endLine: endLine,
                      anchor: anchor,
                      preloaded: preloaded,
                      planScroll: scrollOffset,
                    ),
                    onOpenFolder: _openFolder,
                  )
                : FilePreview(
                    key: ValueKey(resolved!.path),
                    space: widget.space,
                    session: widget.session,
                    path: resolved.path,
                    folder: widget.sheet,
                    git: widget.git,
                    initialLine: jump?.line ?? resolved.line,
                    endLine: jump?.endLine ?? resolved.endLine,
                    startEditing: widget.startEditing || _createdEditPath == resolved.path,
                    editToken: widget.editToken + _localEditToken,
                    initialAnchor: jump?.anchor,
                    preloadedLink: jump?.preloaded,
                    controller: _preview,
                    onAnnotate: widget.onAnnotate,
                    onOpenFolder: _openFolder,
                  ),
          ),
        ],
      );
    }
    final query = widget.view.query.trim();
    final listing = _listing;
    final made = session?.made ?? const <SessionFile>[];
    final plans = session?.plans ?? const <SessionPlan>[];
    final rows = <Widget>[];
    if (query.isNotEmpty) {
      final paths = {...?listing?.files, for (final file in made) file.path};
      final matches = searchFiles(paths, query, _rowLimit);
      if (matches.isEmpty) {
        rows.add(EmptyNote(listing == null ? '正在读取文件列表…' : '没有找到「$query」'));
      } else {
        rows.add(SizedBox(height: 6 * k));
        rows.addAll(
          _spaced([
            for (final match in matches)
              _FileRow(path: match.path, marks: match.marks, onOpen: () => _open(match.path)),
          ], k),
        );
      }
    } else {
      if (made.isNotEmpty || plans.isNotEmpty) {
        rows.add(const _Heading(title: '本会话'));
        rows.addAll(
          _spaced([
            for (final item in plans)
              _FileRow(
                path: item.title.isEmpty ? '计划' : item.title,
                icon: TapIcon.listTodo,
                plain: true,
                meta: item.at == null ? null : clock(item.at!),
                onOpen: () => widget.onView((view) => view.patch(file: FileTarget.plan(item.key))),
              ),
            for (final file in made)
              _FileRow(
                path: file.path,
                meta: file.at == null ? null : clock(file.at!),
                onOpen: () => _open(file.full ?? file.path),
              ),
          ], k),
        );
        rows.add(SizedBox(height: 8 * k));
      }
      rows.add(
        _Heading(
          title: (widget.projectName ?? '').isNotEmpty ? widget.projectName! : '项目文件',
          note: listing == null
              ? null
              : listing.truncated
              ? '前 ${listing.files.length} 个文件'
              : '${listing.files.length} 个文件',
          trailing: TouchHitPad(
            minWidth: 36,
            minHeight: 36,
            child: InspIconButton(
              icon: TapIcon.rotateCw,
              label: '刷新文件列表',
              small: true,
              busy: _loading,
              onTap: () {
                markMdPreviewImagesStale(widget.space, widget.session);
                unawaited(_load(force: true));
              },
            ),
          ),
        ),
      );
      if (_error != null && listing == null) {
        rows.add(
          EmptyNote(
            '读不到文件列表：$_error',
            action: TapTextButton(label: '重试', size: 11.6071, onPressed: () => _load(force: true)),
          ),
        );
      } else if (listing == null) {
        rows.add(const EmptyNote('正在读取文件列表…'));
      } else if (listing.files.isEmpty) {
        rows.add(const EmptyNote('这个目录里没有文件。'));
      } else {
        final tree = <Widget>[];
        _treeRows(tree, buildTree(listing.files), 0);
        rows.addAll(_spaced(tree, k));
      }
    }
    final bottom = widget.sheet ? MediaQuery.viewPaddingOf(context).bottom : 0.0;
    final canCreateFile =
        widget.space.capabilities['fileCreate'] == true && widget.session.isNotEmpty && !widget.readOnly;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _toolbar(c, k, canCreateFile: canCreateFile),
        if (_creatingFile && canCreateFile) _newFileBar(c, k),
        Expanded(
          child: ListView(
            controller: _scroll,
            padding: EdgeInsets.fromLTRB(8 * k, 0, 8 * k, bottom > 16 ? bottom : 16 * k),
            children: rows,
          ),
        ),
      ],
    );
  }

  Future<void> _createNewFile() async {
    if (_newFileBusy || widget.session.isEmpty) return;
    final err = validateNewFilePath(_newFileCtrl.text);
    if (err != null) {
      setState(() => _newFileError = err);
      return;
    }
    final normalized = normalizeNewFilePath(_newFileCtrl.text);
    setState(() {
      _newFileBusy = true;
      _newFileError = null;
    });
    try {
      await widget.space.api.put<Map<String, dynamic>>('/sessions/${Uri.encodeComponent(widget.session)}/file', {
        'path': normalized,
        'content': '',
        'create': true,
      });
      if (!mounted) return;
      unawaited(_load(force: true));
      unawaited(widget.git?.refresh());
      setState(() {
        _creatingFile = false;
        _newFileCtrl.clear();
        _newFileError = null;
        _createdEditPath = normalized;
        _localEditToken++;
      });
      _open(normalized);
    } catch (error) {
      if (mounted) {
        setState(() => _newFileError = error is ApiError ? error.message : '$error');
      }
    } finally {
      if (mounted) setState(() => _newFileBusy = false);
    }
  }

  Widget _toolbar(TapColors c, double k, {required bool canCreateFile}) {
    if (!canCreateFile) return _search(c, k);
    final touch = UiScale.touchOf(context);
    final margin = touch
        ? EdgeInsets.fromLTRB(12 * k, 10 * k, 12 * k, 2 * k)
        : EdgeInsets.fromLTRB(10 * k, 10 * k, 10 * k, 2 * k);
    return Padding(
      padding: margin,
      child: Row(
        spacing: 6 * k,
        children: [
          Expanded(child: _search(c, k, margin: EdgeInsets.zero)),
          Semantics(
            container: true,
            button: true,
            expanded: _creatingFile,
            label: '新建文件',
            onTap: () {
              final next = !_creatingFile;
              setState(() {
                _creatingFile = next;
                _newFileError = null;
              });
              if (next) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) _newFileFocus.requestFocus();
                });
              }
            },
            excludeSemantics: true,
            child: TapButton(
              label: '新建文件',
              icon: TapIcon.plus,
              iconSize: 13 * k,
              height: touch ? 38 : 32 * 13 / 14,
              small: true,
              on: _creatingFile,
              onPressed: () {
                final next = !_creatingFile;
                setState(() {
                  _creatingFile = next;
                  _newFileError = null;
                });
                if (next) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _newFileFocus.requestFocus();
                  });
                }
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _newFileBar(TapColors c, double k) {
    final touch = UiScale.touchOf(context);
    return Container(
      margin: touch
          ? EdgeInsets.fromLTRB(12 * k, 6 * k, 12 * k, 4 * k)
          : EdgeInsets.fromLTRB(10 * k, 6 * k, 10 * k, 4 * k),
      padding: EdgeInsets.all(10 * k),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Semantics(
            label: '新建文件路径',
            textField: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _newFileFocus.requestFocus,
              child: TapFieldFrame(
                focused: _newFileFocus.hasFocus,
                error: _newFileError != null,
                height: touch ? 38 : 32 * k,
                padding: EdgeInsets.symmetric(horizontal: 10 * k),
                child: CupertinoTextField(
                  cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                  controller: _newFileCtrl,
                  focusNode: _newFileFocus,
                  decoration: null,
                  padding: EdgeInsets.zero,
                  style: TapText.mono(12.0714, height: 18.1071, color: c.fg),
                  placeholder: '相对路径，例如 src/utils.ts',
                  placeholderStyle: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg),
                  cursorColor: c.brand,
                  autocorrect: false,
                  enableSuggestions: platformEnableSuggestions(),
                  textInputAction: TextInputAction.done,
                  onChanged: (_) {
                    if (_newFileError != null) setState(() => _newFileError = null);
                  },
                  onSubmitted: (_) => unawaited(_createNewFile()),
                ),
              ),
            ),
          ),
          if (_newFileError != null) FormError(_newFileError!),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8 * k,
            children: [
              TapTextButton(
                label: '取消',
                size: 11.6071,
                onPressed: _newFileBusy
                    ? null
                    : () => setState(() {
                        _creatingFile = false;
                        _newFileCtrl.clear();
                        _newFileError = null;
                      }),
              ),
              TapButton(
                label: _newFileBusy ? '正在创建…' : '创建并编辑',
                icon: TapIcon.filePlus2,
                iconSize: 13 * k,
                small: true,
                primary: true,
                busy: _newFileBusy,
                onPressed: _newFileBusy ? null : () => unawaited(_createNewFile()),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 清單（`.files-list`、`.tree`）列與列之間隔 1。
  List<Widget> _spaced(List<Widget> rows, double k) => [
    for (final (index, row) in rows.indexed) ...[if (index > 0) SizedBox(height: 1 * k), row],
  ];

  /// 檔案樹的一層：目錄在前（點了展開），檔案在後；同一層太多檔案時只畫前面一部分。
  void _treeRows(List<Widget> rows, TreeDir dir, int depth) {
    final open = widget.view.open;
    for (final child in dir.dirs) {
      final expanded = open.contains(child.path);
      final highlighted = _highlightedFolder == child.path;
      rows.add(
        _TreeRow(
          key: highlighted ? _highlightKey : null,
          name: child.name,
          depth: depth,
          dir: true,
          expanded: expanded,
          highlighted: highlighted,
          onTap: () {
            if (_highlightedFolder != null) {
              setState(() {
                _highlightedFolder = null;
                _highlightKey = null;
              });
            }
            widget.onView(
              (view) => view.patch(
                open: view.open.contains(child.path)
                    ? [
                        for (final item in view.open)
                          if (item != child.path) item,
                      ]
                    : [...view.open, child.path],
              ),
            );
          },
        ),
      );
      if (expanded) _treeRows(rows, child, depth + 1);
    }
    for (final path in dir.files.take(_rowLimit)) {
      rows.add(_TreeRow(name: baseName(path), path: path, depth: depth, onTap: () => _open(path)));
    }
    if (dir.files.length > _rowLimit) {
      final c = TapTheme.colorsOf(context);
      final k = cssPx(context);
      rows.add(
        Padding(
          padding: EdgeInsets.fromLTRB((46 + depth * 14) * k, 6 * k, 8 * k, 6 * k),
          child: Text(
            '还有 ${dir.files.length - _rowLimit} 个文件，用搜索查找',
            style: TapText.sans(11.1429, height: 16.7, color: c.mutedFg),
          ),
        ),
      );
    }
  }

  /// 搜尋框（`.files-search`）：32×縮放高（觸控 38），左邊放大鏡，有字時右邊清除鍵；Enter 打開第一個結果。
  Widget _search(TapColors c, double k, {EdgeInsetsGeometry? margin}) {
    final touch = UiScale.touchOf(context);
    final focused = _focus.hasFocus;
    final textStyle = TapText.sans(13, height: 19.5, color: c.fg);
    final placeholderStyle = TapText.sans(13, height: 19.5, color: c.mutedFg);
    return Container(
      height: touch ? 38 : 32 * 13 / 14,
      margin:
          margin ??
          (touch
              ? EdgeInsets.fromLTRB(12 * k, 10 * k, 12 * k, 2 * k)
              : EdgeInsets.fromLTRB(10 * k, 10 * k, 10 * k, 2 * k)),
      padding: EdgeInsets.fromLTRB(10 * k, 0, 3 * k, 0),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: focused ? c.brand : c.border, width: 1 * k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        boxShadow: focused
            ? [BoxShadow(color: mix(c.brand, 0.12, const Color(0x00000000)), spreadRadius: 3 * k)]
            : null,
      ),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _focus.requestFocus,
        child: Row(
          children: [
            TapIconView(TapIcon.search, size: 14 * k, color: focused ? c.brand : c.mutedFg),
            SizedBox(width: 6 * k),
            Expanded(
              child: CupertinoTextField(
                cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                controller: _query,
                focusNode: _focus,
                decoration: null,
                padding: EdgeInsets.zero,
                style: textStyle,
                placeholder: '搜索文件',
                placeholderStyle: placeholderStyle,
                cursorColor: c.brand,
                textInputAction: TextInputAction.search,
                autocorrect: false,
                enableSuggestions: platformEnableSuggestions(),
                onChanged: (text) => widget.onView((view) => view.patch(query: text)),
                onSubmitted: (_) {
                  final query = widget.view.query.trim();
                  if (query.isEmpty) return;
                  final paths = {
                    ...?_listing?.files,
                    for (final file in widget.files?.made ?? const <SessionFile>[]) file.path,
                  };
                  final first = searchFiles(paths, query, 1).firstOrNull;
                  if (first != null) _open(first.path);
                },
              ),
            ),
            if (widget.view.query.isNotEmpty)
              TouchHitPad(
                minWidth: 36,
                minHeight: 36,
                child: InspIconButton(
                  icon: TapIcon.x,
                  label: '清除搜索',
                  small: true,
                  size: 14,
                  width: 24,
                  height: 24,
                  onTap: () {
                    _query.clear();
                    widget.onView((view) => view.patch(query: ''));
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 分段的標題（`.files-heading`）：12×縮放、600、說明灰，右邊是檔案數與可選動作。
class _Heading extends StatelessWidget {
  const _Heading({required this.title, this.note, this.trailing});

  final String title;
  final String? note;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(8 * k, 12 * k, 8 * k, 6 * k),
      child: Semantics(
        header: true,
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(11.1429, height: 16.7, weight: FontWeight.w600, color: c.mutedFg),
              ),
            ),
            if (note != null) Text(note!, style: TapText.sans(10.6786, height: 16, color: c.mutedFg)),
            if (trailing != null) ...[SizedBox(width: 4 * k), trailing!],
          ],
        ),
      ),
    );
  }
}

/// 檔名與目錄（`.changes-file` 的兩行）。
class _NameDir extends StatelessWidget {
  const _NameDir({required this.name, required this.dir, this.marks, this.offset = 0});

  final String name;
  final String dir;
  final List<(int, int)>? marks;
  final int offset;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    TextSpan marked(String text, int from, TextStyle style) {
      final ranges = marks;
      if (ranges == null) return TextSpan(text: text, style: style);
      final spans = <TextSpan>[];
      var at = 0;
      final highlight = style.copyWith(backgroundColor: mix(c.brand, 0.18, const Color(0x00000000)));
      for (final (start, end) in [...ranges]..sort((a, b) => a.$1.compareTo(b.$1))) {
        final s = (start - from).clamp(0, text.length);
        final e = (end - from).clamp(0, text.length);
        if (e <= s || e <= at) continue;
        if (s > at) spans.add(TextSpan(text: text.substring(at, s)));
        spans.add(TextSpan(text: text.substring(s < at ? at : s, e), style: highlight));
        at = e;
      }
      if (at < text.length) spans.add(TextSpan(text: text.substring(at)));
      return TextSpan(style: style, children: spans);
    }

    final nameStyle = TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg);
    final dirStyle = TapText.mono(10.2143, height: 11, color: c.mutedFg);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text.rich(marked(name, offset, nameStyle), maxLines: 1, overflow: TextOverflow.ellipsis),
        if (dir.isNotEmpty) ...[
          SizedBox(height: 1 * k),
          Text.rich(marked(dir, 0, dirStyle), maxLines: 1, overflow: TextOverflow.ellipsis),
        ],
      ],
    );
  }
}

/// 一個檔案（`.files-row`）：圖示、檔名與目錄、右邊的時刻。
class _FileRow extends StatelessWidget {
  const _FileRow({required this.path, required this.onOpen, this.marks, this.meta, this.icon, this.plain = false});

  final String path;
  final VoidCallback onOpen;
  final List<(int, int)>? marks;
  final String? meta;
  final TapIcon? icon;

  /// 不是路徑（計畫的標題）：只寫一行。
  final bool plain;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final parts = plain ? (name: path, dir: '') : splitPath(path);
    return Semantics(
      container: true,
      button: true,
      label: [parts.name, if (parts.dir.isNotEmpty) parts.dir, ?meta].join(' '),
      onTap: onOpen,
      excludeSemantics: true,
      child: _Pressable(
        radius: TapSizes.radiusSm * 7 / 8 * k,
        onTap: onOpen,
        child: Container(
          constraints: BoxConstraints(minHeight: 36 * k),
          padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
          child: Row(
            children: [
              TapIconView(icon ?? _iconOf(path), size: 15 * k, color: c.mutedFg),
              SizedBox(width: 10 * k),
              Expanded(
                child: _NameDir(
                  name: parts.name,
                  dir: parts.dir,
                  marks: marks,
                  offset: path.length - parts.name.length,
                ),
              ),
              if (meta != null) ...[
                SizedBox(width: 10 * k),
                Text(meta!, style: TapText.sans(10.6786, height: 16, color: c.mutedFg)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 檔案樹的一列（`.tree-row`）：依深度縮排 14，目錄有可以轉的箭頭與資料夾圖示。
class _TreeRow extends StatelessWidget {
  const _TreeRow({
    super.key,
    required this.name,
    required this.depth,
    required this.onTap,
    this.path,
    this.dir = false,
    this.expanded = false,
    this.highlighted = false,
  });

  final String name;
  final String? path;
  final int depth;
  final bool dir;
  final bool expanded;
  final bool highlighted;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final radius = TapSizes.radiusXs * 6 / 5 * k;
    return Semantics(
      container: true,
      button: true,
      expanded: dir ? expanded : null,
      label: name,
      onTap: onTap,
      excludeSemantics: true,
      child: _Pressable(
        radius: radius,
        onTap: onTap,
        child: Container(
          constraints: BoxConstraints(minHeight: touch ? 34 * 13 / 14 : 30 * k),
          padding: EdgeInsets.fromLTRB((6 + depth * 14) * k, 0, 8 * k, 0),
          decoration: highlighted
              ? BoxDecoration(
                  color: mix(c.brand, 0.14, const Color(0x00000000)),
                  borderRadius: BorderRadius.circular(radius),
                )
              : null,
          child: Row(
            children: [
              SizedBox(
                width: 13 * k,
                child: dir
                    ? AnimatedRotation(
                        turns: expanded ? 0.25 : 0,
                        duration: TapMotion.fast,
                        child: TapIconView(TapIcon.chevronRight, size: 13 * k, stroke: 2, color: c.mutedFg),
                      )
                    : null,
              ),
              SizedBox(width: 6 * k),
              TapIconView(
                dir ? (expanded ? TapIcon.folderOpen : TapIcon.folder) : _iconOf(path ?? name),
                size: 15 * k,
                color: c.mutedFg,
              ),
              SizedBox(width: 6 * k),
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.0714, height: 18.1, color: dir ? c.fg : c.fg2),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 按著（與滑鼠移上去）時淡灰底。
class _Pressable extends StatefulWidget {
  const _Pressable({required this.child, required this.onTap, required this.radius});

  final Widget child;
  final VoidCallback onTap;
  final double radius;

  @override
  State<_Pressable> createState() => _PressableState();
}

class _PressableState extends State<_Pressable> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final lit = _down || (_over && !UiScale.touchOf(context));
    // 鍵盤：一列一顆按鈕（`.tree-row`、`.files-hit`），外框跟著列的圓角。
    return FocusTap(
      onTap: widget.onTap,
      radius: widget.radius,
      unit: cssPx(context),
      onPress: (down) => setState(() => _down = down),
      child: MouseRegion(
        onEnter: (_) => setState(() => _over = true),
        onExit: (_) => setState(() => _over = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _down = true),
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.onTap,
          child: DecoratedBox(
            decoration: BoxDecoration(color: lit ? c.muted : null, borderRadius: BorderRadius.circular(widget.radius)),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// 檔案大小（`1.2 KB`）。
String formatSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit += 1;
  }
  return '${value < 10 ? value.toStringAsFixed(1) : value.round()} ${units[unit]}';
}

/// 計畫預覽：與檔案預覽共用 Markdown 圖片與連結解析，沒有自身路徑時以會話工作目錄為基準，跳轉後返回還原捲動位置。
class _PlanPreview extends StatefulWidget {
  const _PlanPreview({
    super.key,
    required this.space,
    required this.session,
    required this.text,
    this.restoreScrollOffset,
    this.onRestoredScroll,
    required this.onOpenFile,
    required this.onOpenFolder,
  });

  final ServerSpace space;
  final String session;
  final String text;
  final double? restoreScrollOffset;
  final VoidCallback? onRestoredScroll;
  final void Function(
    String path, {
    int? line,
    int? endLine,
    String? anchor,
    Json? preloaded,
    required double scrollOffset,
  })
  onOpenFile;
  final ValueChanged<String> onOpenFolder;

  @override
  State<_PlanPreview> createState() => _PlanPreviewState();
}

class _PlanPreviewState extends State<_PlanPreview> {
  final _scroll = ScrollController();
  final _anchors = MarkdownAnchorController();
  late MdPreviewImagePool _imagePool = MdPreviewImagePool();

  /// 內容裡的表格現在怎麼排、在看表格還是圖表。
  final _tables = MarkdownTableMemory();
  var _probeSeq = 0;

  @override
  void initState() {
    super.initState();
    _scheduleRestoreIfNeeded();
  }

  @override
  void didUpdateWidget(_PlanPreview old) {
    super.didUpdateWidget(old);
    if (old.session != widget.session) {
      _imagePool.dispose();
      _imagePool = MdPreviewImagePool();
    }
    if (widget.restoreScrollOffset != null && widget.restoreScrollOffset != old.restoreScrollOffset) {
      _scheduleRestoreIfNeeded();
    }
  }

  void _scheduleRestoreIfNeeded() {
    final offset = widget.restoreScrollOffset;
    if (offset == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_scroll.hasClients) {
        _scroll.jumpTo(offset.clamp(0.0, _scroll.position.maxScrollExtent));
      }
      widget.onRestoredScroll?.call();
    });
  }

  @override
  void dispose() {
    _imagePool.dispose();
    _anchors.clear();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _openLocalTarget(ResolvedMarkdownLink resolved) async {
    final seq = ++_probeSeq;
    final result = await _probePreviewLink(widget.space, widget.session, resolved.candidates);
    if (!mounted || seq != _probeSeq) return;
    switch (result) {
      case _ProbeFile(:final path, :final link):
        widget.onOpenFile(
          path,
          line: resolved.line,
          endLine: resolved.endLine,
          anchor: resolved.anchor,
          preloaded: link,
          scrollOffset: _scroll.hasClients ? _scroll.offset : 0.0,
        );
      case _ProbeFileTooLarge(:final path):
        widget.onOpenFile(path, scrollOffset: _scroll.hasClients ? _scroll.offset : 0.0);
      case _ProbeDirectory(:final path):
        widget.onOpenFolder(path);
      case _ProbeNotFound():
        showToast(context, '找不到文件：${resolved.displayPath}', close: '关闭提示');
      case _ProbeError(:final message):
        showToast(context, '无法打开文件：$message', close: '关闭提示');
    }
  }

  void _handleLink(String rawHref) {
    final resolved = resolveMarkdownLink(rawHref, baseFilePath: null);
    switch (resolved.kind) {
      case MarkdownLinkKind.invalid:
        return;
      case MarkdownLinkKind.external:
        if (resolved.url != null) openUrl(context, resolved.url!);
      case MarkdownLinkKind.anchor:
        if (resolved.anchor != null) {
          _anchors.scrollTo(resolved.anchor!, animate: !MediaQuery.disableAnimationsOf(context));
        }
      case MarkdownLinkKind.localPath:
        unawaited(_openLocalTarget(resolved));
    }
  }

  void _handleInlineFile(String rawPath, int? line, int? endLine) {
    final resolved = resolveMarkdownLink(rawPath, baseFilePath: null, allowProjectRootFallback: true);
    if (resolved.kind != MarkdownLinkKind.localPath) return;
    final merged = ResolvedMarkdownLink.localPath(
      candidates: resolved.candidates,
      displayPath: resolved.displayPath,
      line: line ?? resolved.line,
      endLine: endLine ?? resolved.endLine,
      anchor: resolved.anchor,
      trailingSlash: resolved.trailingSlash,
    );
    unawaited(_openLocalTarget(merged));
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return _PreviewSelectionHost(
      child: SingleChildScrollView(
        controller: _scroll,
        padding: EdgeInsets.fromLTRB(14 * k, 12 * k, 14 * k, 16 * k),
        child: widget.text.isEmpty
            ? const SizedBox()
            : MarkdownTableScope(
                memory: _tables,
                block: 'plan',
                child: MarkdownView(
                  widget.text,
                  richPreview: true,
                  blockImages: true,
                  anchors: _anchors,
                  onLink: _handleLink,
                  onFileAt: _handleInlineFile,
                  richImage: (request) => MdPreviewImage(
                    space: widget.space,
                    session: widget.session,
                    baseFilePath: null,
                    pool: _imagePool,
                    src: request.src,
                    darkSrc: request.darkSrc,
                    lightSrc: request.lightSrc,
                    alt: request.alt,
                    widthPx: request.widthPx,
                    widthFraction: request.widthFraction,
                    inLink: request.inLink,
                    onLinkTap: request.onLinkTap,
                  ),
                ),
              ),
      ),
    );
  }
}

class _FilePreviewSheetHost extends StatelessWidget {
  const _FilePreviewSheetHost({required this.controller, required this.child});

  final FilePreviewController controller;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) => RouteBackScope(
      active: controller.editing || controller.canPop,
      allPlatforms: true,
      onPop: () => unawaited(controller.stepBack()),
      child: child,
    ),
  );
}

/// 手機上在對話裡點了檔案打開的那一頁（網頁端 SessionView.tsx 的 openFile 在手機上打開 Preview.tsx 的 PreviewSheet）：從右
/// 推入，標題是檔名，下面跟右側欄「文件」同一份預覽（所在的目錄、大小、在新窗口打开、编辑、网页的标注），左右留 20
/// （`.sheet-body`）。電腦上改在右側欄「文件」裡打開。[onAnnotate] 收到這一頁的 context（先收起這一頁再打開標注）。
Future<void> showFilePreviewSheet(
  BuildContext context, {
  required ServerSpace space,
  required String session,
  required String path,
  int? initialLine,
  int? endLine,
  String? back,
  VoidCallback? onClose,
  void Function(BuildContext sheet, String path)? onAnnotate,
}) {
  final resolved = _resolveFileTarget(path, initialLine, endLine);
  final controller = FilePreviewController();
  final liveTitle = ValueNotifier<String>(splitPath(resolved.path).name);
  void syncTitle() {
    final current = controller.currentPath ?? resolved.path;
    final name = splitPath(current).name;
    if (liveTitle.value != name) liveTitle.value = name;
  }

  controller.addListener(syncTitle);
  return showPageSheet<void>(
    context,
    title: splitPath(resolved.path).name,
    liveTitle: liveTitle,
    back: back,
    onClose: onClose,
    builder: (context) => _FilePreviewSheetHost(
      controller: controller,
      child: FilePreview(
        space: space,
        session: session,
        path: resolved.path,
        initialLine: resolved.line,
        endLine: resolved.endLine,
        inset: 20,
        controller: controller,
        onAnnotate: onAnnotate == null ? null : (path) => onAnnotate(context, path),
      ),
    ),
  ).whenComplete(() {
    controller.removeListener(syncTitle);
    controller.dispose();
    liveTitle.dispose();
  });
}

/// 一個檔案的預覽：上面一列寫所在的目錄與大小，下面是內容（圖、Markdown、文字、網頁與 PDF 的框）；不能在這裡看的寫明。
class FilePreview extends StatefulWidget {
  const FilePreview({
    super.key,
    required this.space,
    required this.session,
    required this.path,
    this.folder = true,
    this.inset = 14,
    this.git,
    this.initialLine,
    this.endLine,
    this.startEditing = false,
    this.editToken = 0,
    this.initialAnchor,
    this.preloadedLink,
    this.controller,
    this.onAnnotate,
    this.onOpenFolder,
  });

  final ServerSpace space;
  final String session;
  final GitFeed? git;

  /// 打開時立即進入 `ConfigEditor` 編輯模式。
  final bool startEditing;
  final int editToken;

  /// 絕對路徑、`~/` 開頭，或相對於會話專案目錄的路徑（未另傳 [initialLine] 時也接受尾端 `:line` / `#Lline`）。
  final String path;

  /// 網頁可以標注：上面一列的「标注」打開全屏的標注（網頁端 PreviewBody 的 onAnnotate）。
  final ValueChanged<String>? onAnnotate;

  /// 點了資料夾連結時交給外層檔案樹展開並高亮；沒有檔案樹（如手機單頁）時傳 null，改顯示輕提示。
  final ValueChanged<String>? onOpenFolder;

  /// 上面一列寫所在的目錄（手機；電腦上目錄在標題列）。
  final bool folder;

  /// 左右（與最下面至少）留多少（CSS 像素）：右側欄是 14；手機上對話裡點了檔案打開的那一頁照 `.sheet-body` 留 20
  /// （上面那一列的右邊照舊 6，按鈕往右多出來）。
  final double inset;

  /// 打開後自動捲動並高亮的起始行（1-based）；可選。
  final int? initialLine;

  /// 與 [initialLine] 搭配使用的結束行（1-based，包含）；未提供時只高亮單行。
  final int? endLine;

  /// 打開 Markdown 後要捲動到的標題錨點（例如 `guide.md#进阶配置`）；可選。
  final String? initialAnchor;

  /// 外層探測時已拿到的預覽回應，避免重複請求。
  final Json? preloadedLink;

  /// 外層用來查詢與控制編輯模式狀態、跳轉歷史與標題的控制柄（例如右側欄或手機單頁的分層返回與未保存確認）。
  final FilePreviewController? controller;

  @override
  State<FilePreview> createState() => _FilePreviewState();
}

typedef _PreviewNavEntry = ({String path, int? line, int? endLine, String? anchor, double scrollOffset, bool source});

class _FilePreviewState extends State<FilePreview> {
  final _scroll = ScrollController();
  final _editorController = ConfigEditorController();
  final _anchors = MarkdownAnchorController();
  final _history = <_PreviewNavEntry>[];
  _PreviewNavEntry? _override;
  late MdPreviewImagePool _imagePool = MdPreviewImagePool();

  /// 內容裡的表格現在怎麼排、在看表格還是圖表。
  final _tables = MarkdownTableMemory();
  var _loadSeq = 0;
  var _probeSeq = 0;
  Json? _link;
  String? _error;
  Uint8List? _bytes;

  /// 文字檔的內容（壓成一行的 JSON 已排版）；不是文字檔、還沒讀到時是 null。
  String? _text;
  var _source = false;

  /// 正在編輯（文字檔的「编辑」）。
  var _editing = false;

  /// 網頁、PDF 的框：第一次載入完了沒有（之前蓋著「正在载入…」），整個框載入失敗的說明。
  var _frameReady = false;
  String? _frameError;

  /// 圖片解不出來（格式不支援、檔案壞了）：整塊換成錯誤的說明（網頁端 Preview.tsx 的 ImageView 的 failed）。
  var _imageFailed = false;

  /// 圖片的寬 × 高（像素），寫在上面那一列的大小後面（網頁端 ImageView 的 onFacts）；讀不出來時是 null。
  String? _imageSize;

  /// 圖片是 SVG 時它在瀏覽器裡原本的大小（`svgNaturalSize`）：Image 解不出 SVG，改用 flutter_svg 畫（網頁端的 img 畫得出來）。
  ({double width, double height})? _svg;

  /// 檔案超過預覽的上限（後端回 413）：預覽不了，上面那一列仍有「下载」。
  var _tooLarge = false;

  /// 正在下載：「下载」換成轉圈的「正在下载…」，按不下。
  var _downloading = false;

  String get _file => '/sessions/${Uri.encodeComponent(widget.session)}/file';

  /// 編輯器讀到的唯讀標記（後端說的）。
  var _readonly = false;

  /// 「代码高亮」上好色的程式碼檔（在背景算；還沒算好、認不得的語言是 null），與它是照哪一份內容算的。
  TextSpan? _code;
  Object? _codeFor;

  /// 行號拆行快取（避免每次重繪重複切分）。
  String? _plainLinesFor;
  List<String> _plainLines = const [];
  TextSpan? _codeLinesFor;
  List<List<TextSpan>> _codeLines = const [];

  /// 目標行號捲動錨點與最近一次已觸發自動捲動的行號。
  GlobalKey? _anchorKey;
  int? _scrolledLine;

  ({String path, int? line, int? endLine}) get _widgetTarget =>
      _resolveFileTarget(widget.path, widget.initialLine, widget.endLine);
  String get _resolvedPath => _override?.path ?? _widgetTarget.path;
  int? get _targetLine => _override != null ? _override!.line : _widgetTarget.line;
  int? get _targetEndLine => _override != null ? _override!.endLine : _widgetTarget.endLine;
  String? get _targetAnchor => _override != null ? _override!.anchor : widget.initialAnchor;
  bool get _canPop => _history.isNotEmpty;

  void _resetImagePool() {
    _imagePool.dispose();
    _imagePool = MdPreviewImagePool();
  }

  void _revalidateImages({bool immediate = false}) {
    _imagePool.requestRevalidate(immediate: immediate);
  }

  @override
  void initState() {
    super.initState();
    if (_targetLine != null) _source = true;
    _editing = widget.startEditing;
    widget.controller?._attach(this);
    _editorController.addListener(_onEditorChanged);
    // 插件開關「代码高亮」：照新的畫法重畫。
    markdownPlugins.addListener(_pluginsChanged);
    if (_editing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.controller?._notify();
      });
    } else {
      unawaited(_load(notify: false, preloadedLink: widget.preloadedLink, scrollAnchor: widget.initialAnchor));
    }
  }

  @override
  void didUpdateWidget(FilePreview old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller?._detach(this);
      widget.controller?._attach(this);
    }
    final before = _resolveFileTarget(old.path, old.initialLine, old.endLine);
    final after = _widgetTarget;
    if (before.path != after.path || old.session != widget.session) {
      _history.clear();
      _override = null;
      _probeSeq++;
      _editing = widget.startEditing;
      _readonly = false;
      _scrolledLine = null;
      _anchorKey = null;
      _source = after.line != null;
      if (_editing) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.controller?._notify();
        });
      } else {
        unawaited(_load(notify: false, preloadedLink: widget.preloadedLink, scrollAnchor: widget.initialAnchor));
      }
    } else if (_override == null &&
        (before.line != after.line ||
            before.endLine != after.endLine ||
            old.initialAnchor != widget.initialAnchor ||
            widget.editToken != old.editToken ||
            (widget.startEditing && !old.startEditing))) {
      _scrolledLine = null;
      _anchorKey = null;
      if (after.line != null) _source = true;
      if (widget.startEditing && !_editing) {
        _editing = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.controller?._notify();
        });
      } else if (widget.initialAnchor != null && !_source && _text != null) {
        _scheduleScrollToAnchor(widget.initialAnchor!);
      }
    }
  }

  void _onEditorChanged() {
    widget.controller?._notify();
  }

  void _setEditing(bool value) {
    if (_editing == value) return;
    setState(() => _editing = value);
    widget.controller?._notify();
  }

  Future<bool> _confirmLeave() async {
    if (!_editing) return true;
    return _editorController.confirmLeave();
  }

  Future<bool> _exitEditing() async {
    if (!_editing) return true;
    final saved = _editorController.hasSaved;
    final ok = await _editorController.confirmLeave();
    if (!ok || !mounted) return false;
    _setEditing(false);
    if (saved || _link == null) unawaited(_load(evictImages: saved));
    return true;
  }

  Future<bool> _popHistory() async {
    if (_history.isEmpty) return false;
    if (!await _confirmLeave()) return false;
    if (!mounted || _history.isEmpty) return false;
    _probeSeq++;
    final prev = _history.removeLast();
    final root = _widgetTarget;
    final isRoot =
        _history.isEmpty &&
        prev.path == root.path &&
        prev.line == root.line &&
        prev.endLine == root.endLine &&
        prev.anchor == widget.initialAnchor;
    _override = isRoot ? null : prev;
    _editing = false;
    _readonly = false;
    _source = prev.source;
    widget.controller?._notify();
    await _load(restoreOffset: prev.scrollOffset);
    return true;
  }

  Future<void> _openLocalTarget(ResolvedMarkdownLink resolved) async {
    if (!await _confirmLeave()) return;
    if (!mounted) return;
    final probeSeq = ++_probeSeq;
    final result = await _probePreviewLink(widget.space, widget.session, resolved.candidates);
    if (!mounted || probeSeq != _probeSeq) return;
    switch (result) {
      case _ProbeFile(:final path, :final link):
        final currentOffset = _scroll.hasClients ? _scroll.offset : 0.0;
        _history.add((
          path: _resolvedPath,
          line: _targetLine,
          endLine: _targetEndLine,
          anchor: _targetAnchor,
          scrollOffset: currentOffset,
          source: _source,
        ));
        _override = (
          path: path,
          line: resolved.line,
          endLine: resolved.endLine,
          anchor: resolved.anchor,
          scrollOffset: 0.0,
          source: resolved.line != null,
        );
        _editing = false;
        _readonly = false;
        _source = resolved.line != null;
        widget.controller?._notify();
        await _load(preloadedLink: link, scrollAnchor: resolved.anchor);
      case _ProbeFileTooLarge(:final path, :final message):
        final currentOffset = _scroll.hasClients ? _scroll.offset : 0.0;
        _history.add((
          path: _resolvedPath,
          line: _targetLine,
          endLine: _targetEndLine,
          anchor: _targetAnchor,
          scrollOffset: currentOffset,
          source: _source,
        ));
        _override = (path: path, line: null, endLine: null, anchor: null, scrollOffset: 0.0, source: false);
        _editing = false;
        _readonly = false;
        _source = false;
        _loadSeq++;
        _resetImagePool();
        _anchors.clear();
        setState(() {
          _link = null;
          _bytes = null;
          _text = null;
          _error = message;
          _tooLarge = true;
        });
        widget.controller?._notify();
      case _ProbeDirectory(:final path):
        if (widget.onOpenFolder != null) {
          widget.onOpenFolder!(path);
        } else {
          showToast(context, '这是文件夹', close: '关闭提示');
        }
      case _ProbeNotFound():
        showToast(context, '找不到文件：${resolved.displayPath}', close: '关闭提示');
      case _ProbeError(:final message):
        showToast(context, '无法打开文件：$message', close: '关闭提示');
    }
  }

  void _handleMarkdownLink(String rawHref) {
    final resolved = resolveMarkdownLink(rawHref, baseFilePath: _resolvedPath);
    switch (resolved.kind) {
      case MarkdownLinkKind.invalid:
        return;
      case MarkdownLinkKind.external:
        if (resolved.url != null) openUrl(context, resolved.url!);
      case MarkdownLinkKind.anchor:
        if (resolved.anchor != null) {
          _anchors.scrollTo(resolved.anchor!, animate: !MediaQuery.disableAnimationsOf(context));
        }
      case MarkdownLinkKind.localPath:
        unawaited(_openLocalTarget(resolved));
    }
  }

  void _handleInlineFile(String rawPath, int? line, int? endLine) {
    final resolved = resolveMarkdownLink(rawPath, baseFilePath: _resolvedPath, allowProjectRootFallback: true);
    if (resolved.kind != MarkdownLinkKind.localPath) return;
    final merged = ResolvedMarkdownLink.localPath(
      candidates: resolved.candidates,
      displayPath: resolved.displayPath,
      line: line ?? resolved.line,
      endLine: endLine ?? resolved.endLine,
      anchor: resolved.anchor,
      trailingSlash: resolved.trailingSlash,
    );
    unawaited(_openLocalTarget(merged));
  }

  void _scheduleRestoreOffset(double offset) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(offset.clamp(0.0, _scroll.position.maxScrollExtent));
    });
  }

  void _scheduleScrollToAnchor(String anchor) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _anchors.scrollTo(anchor, animate: false);
    });
  }

  void _copyPath({bool toast = false}) {
    final path = _resolvedPath;
    if (path.isEmpty) return;
    unawaited(Clipboard.setData(ClipboardData(text: path)));
    if (toast && mounted) {
      showToast(context, '已复制路径', note: path, duration: const Duration(seconds: 2), success: true);
    }
  }

  /// 預覽網址是同源、不帶憑據的能力網址：直接讀、交給系統打開都行。連上的其他伺服器給的換成經本機轉過去的（網頁端的
  /// previewUrl）。
  Uri _urlOf(Json link) =>
      Uri.parse(widget.space.server.connectAddress)
          .resolve(relayPath(link['url'] as String? ?? '', widget.space.relay));

  bool get _usesBridgedRoute => widget.space.server.usesBridgedRoute;

  /// 「在新窗口打开」：交給系統的瀏覽器（網頁端是新分頁）；橋接路徑下系統瀏覽器無釘選／tailnet 路由，直接提示不支援。
  void _openOutside() {
    if (_usesBridgedRoute) {
      showToast(context, '当前连接方式暂不支持在新窗口打开，请通过原网址连接后再试', close: '关闭提示');
      return;
    }
    final link = _link;
    if (link != null) openUrl(context, '${_urlOf(link)}');
  }

  void _pluginsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.controller?._detach(this);
    _imagePool.dispose();
    _anchors.clear();
    _editorController.removeListener(_onEditorChanged);
    _editorController.dispose();
    _scroll.dispose();
    markdownPlugins.removeListener(_pluginsChanged);
    super.dispose();
  }

  List<String> _splitPlainLines(String normalized) {
    if (_plainLinesFor == normalized) return _plainLines;
    final lines = normalized.split('\n');
    if (lines.length > 1 && normalized.endsWith('\n')) lines.removeLast();
    _plainLinesFor = normalized;
    _plainLines = lines;
    return lines;
  }

  List<List<TextSpan>> _splitCodeLines(TextSpan root, String normalized) {
    if (identical(_codeLinesFor, root)) return _codeLines;
    final lines = _splitTextSpanLines(root);
    if (lines.length > 1 && normalized.endsWith('\n')) lines.removeLast();
    _codeLinesFor = root;
    _codeLines = lines;
    return lines;
  }

  void _scheduleScrollToLine(int line, {required double lineHeight, required bool sliver}) {
    if (_scrolledLine == line) return;
    _scrolledLine = line;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _anchorKey?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.28,
          duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 260),
          curve: tapEase,
        );
        return;
      }
      if (sliver && _scroll.hasClients) {
        final pos = _scroll.position;
        final target = ((line - 1) * lineHeight - pos.viewportDimension * 0.28).clamp(0.0, pos.maxScrollExtent);
        _scroll.jumpTo(target);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final refined = _anchorKey?.currentContext;
          if (refined != null) {
            Scrollable.ensureVisible(
              refined,
              alignment: 0.28,
              duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 180),
              curve: tapEase,
            );
          }
        });
        return;
      }
      _scrolledLine = null;
    });
  }

  /// 程式碼檔（與 Markdown 的源碼）照「代码高亮」上色（網頁端 Preview.tsx 的 TextView）；插件沒開時是 null，照純文字。
  TextSpan? _highlighted(String text, String? language, TapColors colors) {
    final later = markdownPlugins.value.highlightLater;
    if (later == null || language == null || text.isEmpty) return null;
    final key = (_text, language, colors, later);
    if (_codeFor != key) {
      _codeFor = key;
      _code = null;
      later(text, language, colors).then((span) {
        if (mounted && _codeFor == key && span != null) setState(() => _code = span);
      });
    }
    return _code;
  }

  /// 向後端換一個預覽網址（打開、重试、存過了都重新換），圖與文字接著讀內容；網頁與 PDF 交給框去載入。
  Future<void> _load({
    bool notify = true,
    Json? preloadedLink,
    bool evictImages = false,
    double? restoreOffset,
    String? scrollAnchor,
  }) async {
    final seq = ++_loadSeq;
    final path = _resolvedPath;
    if (evictImages) {
      markMdPreviewImagesStale(widget.space, widget.session);
    }
    _resetImagePool();
    _anchors.clear();
    void reset() {
      _link = preloadedLink;
      _error = null;
      _bytes = null;
      _text = null;
      _code = null;
      _codeFor = null;
      _plainLinesFor = null;
      _plainLines = const [];
      _codeLinesFor = null;
      _codeLines = const [];
      _frameReady = false;
      _frameError = null;
      _imageFailed = false;
      _imageSize = null;
      _svg = null;
      _tooLarge = false;
      _scrolledLine = null;
      _anchorKey = null;
    }

    if (notify) {
      setState(reset);
    } else {
      reset();
    }
    if (widget.session.isEmpty) {
      if (notify) {
        if (mounted) setState(() => _error = '请先启动团队成员后再预览文件内容');
      } else {
        _error = '请先启动团队成员后再预览文件内容';
      }
      return;
    }
    try {
      final link =
          preloadedLink ??
          await widget.space.api.post<Json>('/sessions/${Uri.encodeComponent(widget.session)}/preview', {'path': path});
      if (!mounted || seq != _loadSeq) return;
      if (preloadedLink == null) setState(() => _link = link);
      final kind = link['kind'];
      if (kind != 'image' && kind != 'text') {
        if (restoreOffset != null) {
          _scheduleRestoreOffset(restoreOffset);
        } else if (_scroll.hasClients) {
          _scroll.jumpTo(0);
        }
        return;
      }
      // 經這台的連線層讀（預設實作跟 http.get 一樣：開一條 client、讀完關掉）。
      final client = widget.space.transport.client();
      final http.Response response;
      try {
        response = await client.get(_urlOf(link));
      } finally {
        client.close();
      }
      if (!mounted || seq != _loadSeq) return;
      if (response.statusCode >= 300) throw Exception('读不到文件（${response.statusCode}）');
      final bytes = response.bodyBytes;
      // 文字檔：壓成一行的 JSON 排版後再顯示，上面那一列在大小後面寫幾行（網頁端 TextView 的 prettify、onFacts）；讀到時算一次。
      final text = kind == 'text'
          ? prettifyJson(link['name'] as String? ?? path, utf8.decode(bytes, allowMalformed: true))
          : null;
      // 圖片：只讀檔頭的寬高；解不出來的不寫（網頁端載入失敗時不呼叫 onFacts）。SVG 先解析一次，壞掉的照解不出來的圖寫
      // 「图片无法显示」，好的照瀏覽器的 naturalWidth 寫寬 × 高（只寫 viewBox 的是 300 × 150 這類預設的大小）。
      String? size;
      ({double width, double height})? svg;
      var failed = false;
      if (kind == 'image') {
        final vector = isSvg(bytes);
        try {
          if (vector) await svgSizeOf(bytes);
          final got = vector ? (svg = svgNaturalSize(bytes)) : await imageSizeOf(bytes);
          size = '${got.width.round()} × ${got.height.round()}';
        } catch (_) {
          failed = vector;
        }
        if (!mounted || seq != _loadSeq) return;
      }
      setState(() {
        _bytes = kind == 'text' ? null : bytes;
        _text = text;
        _imageSize = size;
        _svg = svg;
        if (failed) _imageFailed = true;
      });
      if (restoreOffset != null) {
        _scheduleRestoreOffset(restoreOffset);
      } else if (scrollAnchor != null && !_source && fileKind(path) == FileKind.markdown) {
        _scheduleScrollToAnchor(scrollAnchor);
      } else if (_targetLine == null && _scroll.hasClients) {
        _scroll.jumpTo(0);
      }
    } catch (error) {
      if (mounted && seq == _loadSeq) {
        setState(() {
          // 連線層帶代碼的錯誤（指紋不符、要登入 Tailscale…）照第 6 節的文案，不併成連不上。
          _error = error is TransportError && error.code.isNotEmpty ? error.message : '$error';
          _tooLarge = error is ApiError && error.status == 413;
        });
      }
    }
  }

  /// 「下载」：每次向後端換一個下載用的網址（`download: true`：只送原檔、當成附件、不限大小；預覽網址 30 分鐘後失效，不沿用），
  /// 交給平台。Mac 存好後提示存到哪裡、可以在 Finder 裡顯示；網頁版由瀏覽器顯示下載，iPhone 由分享面板接手，不另外提示。
  /// [origin] 是按鈕在畫面上的位置（iPad 的分享面板從這裡指出來）。
  Future<void> _download(Rect? origin) async {
    if (_downloading || widget.session.isEmpty) return;
    final path = _resolvedPath;
    setState(() => _downloading = true);
    try {
      final link = await widget.space.api.post<Json>('/sessions/${Uri.encodeComponent(widget.session)}/preview', {
        'path': path,
        'download': true,
      });
      final name = link['name'] as String? ?? splitPath(path).name;
      final mime = (link['mime'] as String? ?? '').split(';').first.trim();
      final downloader = fileDownloader;
      final outcome = await downloader.download(
        _urlOf(link),
        name: name,
        mime: mime.isEmpty ? null : mime,
        origin: origin,
        transport: widget.space.transport,
      );
      final saved = outcome.path;
      if (!mounted || outcome.done != DownloadDone.saved || saved == null) return;
      final reveal = downloader.revealLabel;
      showToast(
        context,
        '已保存至 下载',
        note: baseName(saved),
        success: true,
        action: reveal == null ? null : (label: reveal, run: () => unawaited(downloader.reveal(saved))),
        close: '关闭提示',
      );
    } catch (error) {
      if (mounted) showToast(context, '下载失败：${downloadFailure(error)}', close: '关闭提示');
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final path = _resolvedPath;
    if (_editing) {
      final split = splitPath(path);
      final editor = ConfigEditor(
        file: AgentFile(id: 'file', label: split.name, path: path, format: ''),
        header: false,
        showClose: false,
        popScope: false,
        controller: _editorController,
        readonly: _readonly,
        initialLine: _targetLine,
        // 語言照專案裡的路徑選（網頁端 FileEditor 拿 path 比對 CodeMirror 的檔名規則）。
        languageName: path,
        load: () async {
          final json = await widget.space.api.get<Map<String, dynamic>>(
            '$_file?path=${Uri.encodeQueryComponent(path)}',
          );
          if (mounted && json['readonly'] == true && !_readonly) setState(() => _readonly = true);
          return AgentFileOpened.fromJson(json);
        },
        save: (content, etag, force) async {
          final result = await widget.space.api.put<Map<String, dynamic>>(_file, {
            'path': path,
            'content': content,
            'etag': etag,
            'force': force,
          });
          unawaited(widget.git?.refresh());
          return result['etag'] is String ? result['etag'] as String : '';
        },
        // 存過了：預覽重新讀並清除圖片快取。
        onClose: (saved) {
          _setEditing(false);
          if (saved || _link == null) unawaited(_load(evictImages: saved));
        },
      );
      if (widget.controller != null) return editor;
      return RouteBackScope(active: true, allPlatforms: true, onPop: () => unawaited(_exitEditing()), child: editor);
    }
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final link = _link;
    final split = splitPath(path);
    final kind = link?['kind'] as String?;
    final bytes = _bytes;
    final text = _text;
    final targetLine = _targetLine;
    final targetEnd = _targetEndLine;
    final lineTag = targetLine == null
        ? null
        : (targetEnd != null && targetEnd > targetLine ? '第 $targetLine–$targetEnd 行' : '第 $targetLine 行');
    final facts = link == null
        ? (lineTag ?? '')
        : [
            formatSize((link['size'] as num?)?.toInt() ?? 0),
            ?(text == null ? null : lineFact(text)),
            ?lineTag,
            ?_imageSize,
          ].join(' · ');
    final frames = webFramesAvailable;
    final pdf = pdfFramesAvailable;
    // 能在這裡看的（網頁端的 inlineKind）；網頁與 PDF 撐滿可視高度、由框自己捲動，讀取中先照副檔名（fillsHeight）。
    final inline = link != null && inlinePreview(kind, frames: frames, pdf: pdf);
    final fills = fillsHeight(path, kind, frames: frames, pdf: pdf);
    final markdown = fileKind(path) == FileKind.markdown;
    final bottom = UiScale.mobileOf(context) ? MediaQuery.viewPaddingOf(context).bottom : 0.0;
    final retry = _RetryButton(onPressed: () => unawaited(_load(evictImages: true)));
    Widget? sliverCode;
    Widget? sliverTools;
    Widget body = const SizedBox.shrink();
    if (_error != null) {
      body = _State(text: _error!, error: true, fill: fills, action: retry);
    } else if (link == null) {
      body = _State(text: '正在准备预览…', spinner: true, fill: fills);
    } else if (inline && framedKind(kind)) {
      if (_usesBridgedRoute) {
        body = _State(text: '当前连接方式暂不支持网页或 PDF 预览，请通过原网址连接后再试', fill: fills);
      } else {
        final url = _urlOf(link);
        body = _frameError != null
            ? _State(text: _frameError!.isEmpty ? '载入失败' : '载入失败：$_frameError', error: true, fill: true, action: retry)
            : _FrameBox(
                // 換了預覽網址（重试、存過了）就重新建一個框。
                key: ValueKey(url),
                url: url,
                title: link['name'] as String? ?? split.name,
                // 網頁加沙盒、PDF 不加（網頁端 Frame 的 sandboxed）。
                sandboxed: kind == 'html',
                ready: _frameReady,
                onLoad: () {
                  if (mounted) setState(() => _frameReady = true);
                },
                onError: (message) {
                  if (mounted) setState(() => _frameError = message);
                },
              );
      }
    } else if (inline) {
      if (kind == 'text' ? text == null : bytes == null) {
        body = const _State(text: '正在读取文件…', spinner: true);
      } else if (kind == 'image' && _imageFailed) {
        body = _State(text: imageFailedText(isWebApp), error: true);
      } else if (kind == 'image') {
        final imageBytes = bytes!;
        // `.preview-stage`：至少 160 高，最多是可視高度減 190（圖減 192，扣掉上下的框線）；1 的框、--radius-md 的圓角，
        // 底是 --surface 上每 16 見方右上、左下各一塊 --muted 的格子（透明的圖看得出來）。圖照原本的像素大小（一個像素是
        // 網頁端的一個 CSS 像素），放不下時照比例縮小，置中。
        final screen = MediaQuery.sizeOf(context).height;
        final dpr = MediaQuery.devicePixelRatioOf(context);
        // 看圖：SVG 跟一般的圖一樣照原本的大小、襯深色底（網頁端這裡不給 vector、backdrop）。
        void view() => showImageViewer(
          context,
          load: () async => imageBytes,
          label: link['name'] as String? ?? split.name,
          vector: false,
        );
        void failed() {
          // 畫的途中不能改狀態：下一格再換成錯誤的說明。
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_imageFailed) setState(() => _imageFailed = true);
          });
        }

        final svg = _svg;
        body = LayoutBuilder(
          builder: (context, constraints) {
            final maxWidth = constraints.maxWidth.isFinite ? constraints.maxWidth : MediaQuery.sizeOf(context).width;
            final cacheWidth = (maxWidth * dpr * 2).round().clamp(256, 2560);
            return Container(
              constraints: BoxConstraints(minHeight: 160 * k, maxHeight: math.max(160 * k, screen - 190 * k)),
              decoration: BoxDecoration(
                border: Border.all(color: c.border, width: 1 * k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              clipBehavior: Clip.antiAlias,
              child: CustomPaint(
                painter: Checkerboard(cell: 16 * k, base: c.surface, ink: c.muted),
                child: Center(
                  heightFactor: 1,
                  // 點圖片全螢幕看，雙指或滾輪縮放，跟對話裡的圖片同一個檢視器（網頁端 Preview.tsx 的 ImageView：
                  // `.preview-image` 是只包著圖的按鈕，游標 zoom-in，名稱「全屏查看，可以缩放」；看圖的名稱是檔名）。點擊的動作
                  // 也放在語意上：excludeSemantics 會一併拿掉 GestureDetector 的點擊，VoiceOver、網頁版的語意層按不下去。
                  // 鍵盤（`button.preview-image`）：Tab 移得到、Enter／空白鍵打開，外框是方角。
                  child: FocusTap(
                    onTap: view,
                    unit: k,
                    child: Semantics(
                      button: true,
                      label: '全屏查看，可以缩放',
                      onTap: view,
                      excludeSemantics: true,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.zoomIn,
                        child: GestureDetector(
                          onTap: view,
                          child: svg != null
                              // SVG 照瀏覽器原本的大小，放不下時照比例縮小（`max-width: 100%`、`object-fit: contain`）。
                              ? FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: SizedBox(
                                    width: svg.width * k,
                                    height: svg.height * k,
                                    child: SvgPicture.memory(
                                      imageBytes,
                                      fit: BoxFit.contain,
                                      errorBuilder: (context, error, stack) {
                                        failed();
                                        return const SizedBox.shrink();
                                      },
                                    ),
                                  ),
                                )
                              : Image.memory(
                                  imageBytes,
                                  scale: 1 / k,
                                  fit: BoxFit.contain,
                                  cacheWidth: cacheWidth,
                                  errorBuilder: (context, error, stack) {
                                    failed();
                                    return const SizedBox.shrink();
                                  },
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      } else {
        final shown = text ?? '';
        final truncated = ((link['size'] as num?)?.toInt() ?? 0) > 1024 * 1024;
        final tools = (markdown || truncated)
            ? SelectionContainer.disabled(
                child: PullUp(
                  by: 6 * k,
                  child: Padding(
                    padding: EdgeInsets.only(bottom: 4 * k),
                    child: Row(
                      children: [
                        if (truncated)
                          Expanded(
                            child: Text(
                              '文件较大，只显示前 1 MB。',
                              style: TapText.sans(11.1429, height: 16.7, color: c.mutedFg),
                            ),
                          )
                        else
                          const Spacer(),
                        if (markdown) ...[
                          if (truncated) SizedBox(width: 8 * k),
                          Transform.translate(
                            offset: Offset(8 * k, 0),
                            child: TapTextButton(
                              label: _source ? '查看排版' : '查看源码',
                              height: hitOf(context),
                              onPressed: () {
                                setState(() {
                                  _source = !_source;
                                  if (_source) _scrolledLine = null;
                                });
                              },
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              )
            : null;
        if (markdown && !_source) {
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ?tools,
              // `.md.preview-md`：14×縮放（觸控 13）、行高 1.65，上 2、下 4。
              _PreviewSelectionHost(
                child: Padding(
                  padding: EdgeInsets.only(top: 2 * k, bottom: 4 * k),
                  child: MarkdownTableScope(
                    memory: _tables,
                    block: path,
                    child: MarkdownView(
                      shown,
                      key: ValueKey(path),
                      fontSize: 13,
                      lineHeight: 1.65,
                      richPreview: true,
                      anchors: _anchors,
                      onLink: _handleMarkdownLink,
                      onFileAt: _handleInlineFile,
                      richImage: (request) => MdPreviewImage(
                        space: widget.space,
                        session: widget.session,
                        baseFilePath: path,
                        pool: _imagePool,
                        src: request.src,
                        darkSrc: request.darkSrc,
                        lightSrc: request.lightSrc,
                        alt: request.alt,
                        widthPx: request.widthPx,
                        widthFraction: request.widthFraction,
                        inLink: request.inLink,
                        onLinkTap: request.onLinkTap,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        } else if (shown.isEmpty) {
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ?tools,
              Container(
                padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 12 * k),
                decoration: BoxDecoration(
                  color: c.surface,
                  border: Border.all(color: c.border, width: 1 * k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                ),
                child: const SelectableRegionText(text: '（空文件）'),
              ),
            ],
          );
        } else {
          final normalized = shown.replaceAll('\r\n', '\n');
          final code = _highlighted(normalized, markdown ? 'markdown' : languageOf(path), c);
          final codeLines = code == null ? null : _splitCodeLines(code, normalized);
          final plainLines = codeLines == null ? _splitPlainLines(normalized) : null;
          final totalLines = codeLines?.length ?? plainLines!.length;
          final clampedStart = targetLine == null || totalLines == 0 ? null : targetLine.clamp(1, totalLines);
          final clampedEnd = clampedStart == null ? null : (targetEnd ?? clampedStart).clamp(clampedStart, totalLines);
          final useSliver = totalLines > _sliverLineThreshold;
          final lineHeightPx = 11.1429 * 1.6 * UiScale.scaleOf(context);
          if (clampedStart != null) {
            _anchorKey ??= GlobalKey(debugLabel: 'preview-line-$clampedStart');
            _scheduleScrollToLine(clampedStart, lineHeight: lineHeightPx, sliver: useSliver);
          }
          final bg = code != null ? c.codeBg : c.surface;
          final borderColor = code != null ? c.codeBorder : c.border;
          final fg = code != null ? c.codeFg : c.fg;
          final textStyle = TapText.mono(11.1429, height: 11.1429 * 1.6, color: fg);
          final digits = math.max(2, '$totalLines'.length);
          final gutterWidth = (digits * 7.2 + 12) * k;
          final highlightBg = mix(c.brand, dark ? 0.22 : 0.14, const Color(0x00000000));
          final mutedGutter = mix(c.mutedFg, 0.72, bg);
          final radius = TapSizes.radiusMd * k;

          Widget buildRow(int index) {
            final lineNo = index + 1;
            final inRange = clampedStart != null && lineNo >= clampedStart && lineNo <= clampedEnd!;
            final lineNoStyle = TapText.mono(
              10.2143,
              height: 11.1429 * 1.6,
              color: inRange ? c.brand : mutedGutter,
              weight: inRange ? FontWeight.w600 : FontWeight.w400,
            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
            final Widget content;
            if (codeLines != null) {
              final spans = codeLines[index];
              content = spans.isEmpty
                  ? Text('', style: textStyle)
                  : Text.rich(TextSpan(style: textStyle, children: spans));
            } else {
              content = Text(plainLines![index], style: textStyle);
            }
            return Container(
              key: clampedStart == lineNo ? _anchorKey : null,
              decoration: inRange
                  ? BoxDecoration(
                      color: highlightBg,
                      border: Border(
                        left: BorderSide(color: c.brand, width: 2 * k),
                      ),
                    )
                  : null,
              padding: EdgeInsets.fromLTRB(inRange ? 4 * k : 6 * k, 0, 12 * k, 0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SelectionContainer.disabled(
                    child: SizedBox(
                      width: gutterWidth,
                      child: Padding(
                        padding: EdgeInsets.only(right: 10 * k),
                        child: Text(
                          '$lineNo',
                          textAlign: TextAlign.right,
                          maxLines: 1,
                          softWrap: false,
                          style: lineNoStyle,
                        ),
                      ),
                    ),
                  ),
                  Expanded(child: content),
                ],
              ),
            );
          }

          if (useSliver) {
            sliverTools = tools;
            sliverCode = SliverList.builder(
              itemCount: totalLines,
              itemBuilder: (context, index) {
                final first = index == 0;
                final last = index == totalLines - 1;
                final side = BorderSide(color: borderColor, width: 1 * k);
                return Container(
                  padding: EdgeInsets.only(top: first ? 10 * k : 0, bottom: last ? 10 * k : 0),
                  decoration: BoxDecoration(
                    color: bg,
                    border: Border(
                      left: side,
                      right: side,
                      top: first ? side : BorderSide.none,
                      bottom: last ? side : BorderSide.none,
                    ),
                    borderRadius: first || last
                        ? BorderRadius.vertical(
                            top: first ? Radius.circular(radius) : Radius.zero,
                            bottom: last ? Radius.circular(radius) : Radius.zero,
                          )
                        : null,
                  ),
                  child: buildRow(index),
                );
              },
            );
          } else {
            body = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ?tools,
                _PreviewSelectionHost(
                  child: _LineJoinSelection(
                    child: Container(
                      clipBehavior: Clip.antiAlias,
                      decoration: BoxDecoration(
                        color: bg,
                        border: Border.all(color: borderColor, width: 1 * k),
                        borderRadius: BorderRadius.circular(radius),
                      ),
                      child: Padding(
                        padding: EdgeInsets.symmetric(vertical: 10 * k),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [for (var i = 0; i < totalLines; i++) buildRow(i)],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          }
        }
      }
    } else {
      // 這台不能在這裡看的（網頁端的 FileCard）：網頁版的瀏覽器沒有 PDF 檢視器、沒有放網頁的框的平台，與其他種類。
      body = _FileCard(
        name: link['name'] as String? ?? split.name,
        facts: '$facts · ${(link['mime'] as String? ?? '').split(';').first}',
        note: fileCardNote(kind, browser: webFramesInBrowser),
        onOpen: _openOutside,
      );
    }
    final bar = _bar(
      c,
      k,
      folder: widget.folder ? split.dir : '',
      facts: facts,
      open: inline && !_usesBridgedRoute,
      download: link != null || _tooLarge,
      edit: kind == 'text',
      annotate: widget.onAnnotate != null && kind == 'html' && inline && !_usesBridgedRoute,
    );
    // 右側欄最下面至少 16；那一頁照 `.sheet-body` 至少 20。
    final least = widget.inset > 14 ? widget.inset : 16.0;
    final padBottom = bottom > least * k ? bottom : least * k;
    final Widget view;
    if (fills) {
      // 網頁與 PDF（`.preview-pane.is-frame`）：框撐滿上面那一列底下剩的高度，捲動交給框。
      view = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          bar,
          Expanded(
            child: Padding(padding: EdgeInsets.fromLTRB(widget.inset * k, 0, widget.inset * k, padBottom), child: body),
          ),
        ],
      );
    } else if (sliverCode != null) {
      view = _PreviewSelectionHost(
        child: _LineJoinSelection(
          child: CustomScrollView(
            controller: _scroll,
            slivers: [
              SliverToBoxAdapter(child: SelectionContainer.disabled(child: bar)),
              if (sliverTools != null)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: widget.inset * k),
                    child: sliverTools,
                  ),
                ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(widget.inset * k, 0, widget.inset * k, padBottom),
                sliver: sliverCode,
              ),
            ],
          ),
        ),
      );
    } else {
      view = SingleChildScrollView(
        controller: _scroll,
        padding: EdgeInsets.only(bottom: padBottom),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            bar,
            Padding(
              padding: EdgeInsets.symmetric(horizontal: widget.inset * k),
              child: body,
            ),
          ],
        ),
      );
    }
    // 右鍵（網頁端 Preview.tsx 的 onContextMenu）：網頁、PDF 在框裡，右鍵交給框；還沒準備好預覽時沒有。
    final framed = inline && framedKind(kind);
    final content = BrowserContextMenuGuard(
      enabled: link != null && !framed,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onSecondaryTapUp: link == null || framed ? null : (details) => _menu(details.globalPosition, kind),
        child: view,
      ),
    );
    if (widget.controller == null && _canPop) {
      return RouteBackScope(active: true, allPlatforms: true, onPop: () => unawaited(_popHistory()), child: content);
    }
    return content;
  }

  /// 預覽的右鍵選單（「文件的操作」）：文字檔可以「编辑」（跟上面那一列的「编辑」一樣），都可以「复制路径」（放進剪貼簿，
  /// 不另外提示，照網頁端）。選單在游標旁邊。
  void _menu(Offset global, String? kind) {
    final at = overlayPoint(context, global);
    showContextMenu(
      context,
      x: at.dx,
      y: at.dy,
      items: [
        if (kind == 'text') MenuEntry(id: 'edit', label: '编辑', icon: TapIcon.pencil, run: () => _setEditing(true)),
        MenuEntry(id: 'copy', label: '复制路径', icon: TapIcon.copy, run: () => _copyPath()),
      ],
    );
  }

  /// 上面那一列（`.preview-bar`：至少 44 高、上下 6、項目間隔 10）：所在的目錄（撐滿剩下的寬，太長時省略）、大小，右邊
  /// 「在新窗口打开」（在這裡看得到的才有，看不到的在下面的卡片裡）、「下载」（每一種都有，檔案太大預覽不了時也有）、「编辑」
  /// （文字檔）與「标注」（網頁，會話執行中）。按鈕往右多出 8（`.preview-open` 的 `margin: 0 -8px 0 auto`）：這一列比內容
  /// 寬 8，兩顆按鈕之間隔 10−8；沒有目錄時剩下的寬平分在每顆按鈕的左邊。
  Widget _bar(
    TapColors c,
    double k, {
    required String folder,
    required String facts,
    required bool open,
    required bool download,
    required bool edit,
    required bool annotate,
  }) {
    final touch = UiScale.touchOf(context);
    final height = touch ? 31.6 : 32 * k;
    final buttons = [
      if (widget.controller == null && _canPop)
        TapTextButton(
          label: '返回',
          icon: TapIcon.arrowLeft,
          iconSize: 14 * k,
          gap: 6 * k,
          height: height,
          onPressed: () => unawaited(_popHistory()),
        ),
      if (open)
        TapTextButton(
          label: '在新窗口打开',
          icon: TapIcon.externalLink,
          iconSize: 14 * k,
          gap: 6 * k,
          height: height,
          onPressed: _openOutside,
        ),
      // 存下檔案原本的位元組；按鈕的位置交給分享面板。
      if (download)
        Builder(
          builder: (context) => TapTextButton(
            label: _downloading ? '正在下载…' : '下载',
            icon: TapIcon.download,
            busy: _downloading,
            iconSize: 14 * k,
            gap: 6 * k,
            height: height,
            onPressed: _downloading ? null : () => unawaited(_download(_rectOf(context))),
          ),
        ),
      // 文字檔可以在這裡編輯。
      if (edit)
        TapTextButton(
          label: '编辑',
          icon: TapIcon.pencil,
          iconSize: 14 * k,
          gap: 6 * k,
          height: height,
          onPressed: () => _setEditing(true),
        ),
      // 網頁可以標注（在網頁上點元素、框一块、手绘，写好放进输入框）。
      if (annotate)
        TapTextButton(
          label: '标注',
          icon: TapIcon.mousePointerClick,
          iconSize: 14 * k,
          gap: 6 * k,
          height: height,
          onPressed: () => widget.onAnnotate?.call(_resolvedPath),
        ),
    ];
    final factsStyle = TapText.sans(
      11.1429,
      height: 16.7,
      color: c.mutedFg,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    // 按鈕先拿到自己的寬，左邊的目錄與大小放不下時讓出來（右側欄最窄 320 時，三顆按鈕加上大小會超出）：第一顆左邊隔 10、
    // 之後隔 2。
    final pressed = [
      for (final (index, button) in buttons.indexed)
        Padding(
          padding: EdgeInsets.only(left: index == 0 ? (folder.isEmpty && facts.isEmpty && !touch ? 0 : 10 * k) : 2 * k),
          child: button,
        ),
    ];
    Widget wrapTouchCopy(Widget child) {
      if (!touch || _resolvedPath.isEmpty) return child;
      return Semantics(
        button: true,
        label: '复制路径 $_resolvedPath',
        onTap: () => _copyPath(toast: true),
        excludeSemantics: true,
        child: TouchHitPad(
          minHeight: 36,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _copyPath(toast: true),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TapIconView(TapIcon.copy, size: 12 * k, color: c.mutedFg),
                SizedBox(width: 5 * k),
                Flexible(child: child),
              ],
            ),
          ),
        ),
      );
    }

    final Widget row;
    if (folder.isNotEmpty) {
      row = Row(
        children: [
          Expanded(
            child: wrapTouchCopy(
              _FolderFacts(
                folder: folder,
                folderStyle: TapText.mono(10.6786, height: 16, color: c.mutedFg),
                facts: facts,
                factsStyle: factsStyle,
                gap: 10 * k,
              ),
            ),
          ),
          ...pressed,
        ],
      );
    } else {
      // 沒有目錄時剩下的寬平分在每顆按鈕的左邊（網頁端每顆按鈕 `margin-left: auto`）：大小在最左邊、放不下時省略。
      final label = facts.isNotEmpty ? facts : (touch ? splitPath(_resolvedPath).name : '');
      row = Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          if (label.isNotEmpty)
            Flexible(
              child: wrapTouchCopy(
                Text(label, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: factsStyle),
              ),
            )
          else
            const SizedBox.shrink(),
          ...pressed,
        ],
      );
    }
    return Container(
      constraints: BoxConstraints(minHeight: 44 * k),
      padding: EdgeInsets.fromLTRB(widget.inset * k, 6 * k, (widget.inset - 8) * k, 6 * k),
      child: row,
    );
  }
}

/// 上面那一列左邊的目錄與大小：目錄撐滿剩下的寬（太長時省略），大小接在後面（隔 [gap]）；連大小都放不下時只寫大小、照寬省略。
class _FolderFacts extends StatelessWidget {
  const _FolderFacts({
    required this.folder,
    required this.folderStyle,
    required this.facts,
    required this.factsStyle,
    required this.gap,
  });

  final String folder;
  final TextStyle folderStyle;
  final String facts;
  final TextStyle factsStyle;
  final double gap;

  @override
  Widget build(BuildContext context) {
    final folderText = Text(folder, maxLines: 1, overflow: TextOverflow.ellipsis, style: folderStyle);
    if (facts.isEmpty) return Row(children: [Expanded(child: folderText)]);
    return LayoutBuilder(
      builder: (context, box) {
        final painter = TextPainter(
          text: TextSpan(text: facts, style: factsStyle),
          textDirection: TextDirection.ltr,
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        )..layout();
        final width = painter.width;
        painter.dispose();
        if (width + gap > box.maxWidth) {
          return Row(
            children: [
              Expanded(
                child: Text(facts, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: factsStyle),
              ),
            ],
          );
        }
        return Row(
          children: [
            Expanded(child: folderText),
            SizedBox(width: gap),
            Text(facts, maxLines: 1, softWrap: false, style: factsStyle),
          ],
        );
      },
    );
  }
}

/// 元件在畫面上的範圍（分享面板從這裡指出來）；還沒排版時是 null。
Rect? _rectOf(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.hasSize) return null;
  return box.localToGlobal(Offset.zero) & box.size;
}

/// 「重试」（`.text-button`：14 的圖示接字）。
class _RetryButton extends StatelessWidget {
  const _RetryButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return TapTextButton(
      label: '重试',
      icon: TapIcon.rotateCcw,
      iconSize: 14 * k,
      gap: 6 * k,
      height: UiScale.touchOf(context) ? 31.6 : 32 * k,
      onPressed: onPressed,
    );
  }
}

/// 網頁、PDF 的框（`.preview-framebox` 裡的 `.preview-frame`）：撐滿外層的高，1 的框線、中等圓角、白底（網頁通常預設白底，
/// 深色主題下也不讓透明的底透出面板），第一次載入完之前蓋著「正在载入…」（`.preview-state.is-overlay`，不擋手指）。
class _FrameBox extends StatelessWidget {
  const _FrameBox({
    super.key,
    required this.url,
    required this.title,
    required this.sandboxed,
    required this.ready,
    required this.onLoad,
    required this.onError,
  });

  final Uri url;
  final String title;
  final bool sandboxed;
  final bool ready;
  final VoidCallback onLoad;
  final ValueChanged<String> onError;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final radius = TapSizes.radiusMd * k;
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: const Color(0xffffffff),
            border: Border.all(color: c.border, width: 1 * k),
            borderRadius: BorderRadius.circular(radius),
          ),
          child: Padding(
            padding: EdgeInsets.all(1 * k),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(innerRadius(radius, 1 * k)),
              child: WebFrame(url: url, sandboxed: sandboxed, title: title, onLoad: onLoad, onError: onError),
            ),
          ),
        ),
        if (!ready) const IgnorePointer(child: _State(text: '正在载入…', spinner: true, overlay: true)),
      ],
    );
  }
}

/// 不能在這裡預覽的檔案（`.preview-file`）：上 32、左右 12、下 16，項目間隔 6、置中；28 的檔案圖示（線寬 1.5，下面多空 4）、
/// 檔名（14×縮放、600）、大小與類型（等寬 11.5×縮放）、一句說明（13×縮放、行高 1.6），底下一顆「在新窗口打开」（上面多空 12）。
class _FileCard extends StatelessWidget {
  const _FileCard({required this.name, required this.facts, required this.note, required this.onOpen});

  final String name;
  final String facts;
  final String note;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(12 * k, 32 * k, 12 * k, 16 * k),
      child: Column(
        children: [
          TapIconView(TapIcon.file, size: 28 * k, stroke: 1.5, color: c.mutedFg),
          SizedBox(height: 10 * k),
          Text(
            name,
            textAlign: TextAlign.center,
            style: TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: c.fg),
          ),
          SizedBox(height: 6 * k),
          Text(
            facts,
            textAlign: TextAlign.center,
            style: TapText.mono(10.6786, height: 16, color: c.mutedFg),
          ),
          SizedBox(height: 6 * k),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 28 * 12.0714),
            child: Text(
              note,
              textAlign: TextAlign.center,
              style: TapText.sans(12.0714, height: 19.3, color: c.fg2),
            ),
          ),
          SizedBox(height: 18 * k),
          TapButton(label: '在新窗口打开', icon: TapIcon.externalLink, iconSize: 15, onPressed: onOpen),
        ],
      ),
    );
  }
}

/// 讀取中、錯誤（`.preview-state`）：置中的一段說明（13×縮放、行高 1.6，最寬 28 個字），上面是轉圈或紅色的警示（18），
/// 間隔 10，至少 220 高、上下 24、左右 12。[fill] 撐滿外層的高（網頁、PDF 的 `.is-frame`），[overlay] 蓋在框上
/// （`.is-overlay`：不留最小高度）。
/// 右側欄「文件」的圖片解不出來時的說明（網頁端 Preview.tsx：「图片无法显示，可能是浏览器不支持的格式。」）；原生版沒有
/// 瀏覽器，寫「此应用」。
String imageFailedText(bool web) => web ? '图片无法显示，可能是浏览器不支持的格式。' : '图片无法显示，可能是此应用不支持的格式。';

class _State extends StatelessWidget {
  const _State({
    required this.text,
    this.error = false,
    this.spinner = false,
    this.fill = false,
    this.overlay = false,
    this.action,
  });

  final String text;
  final bool error;
  final bool spinner;
  final bool fill;
  final bool overlay;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (error)
          TapIconView(TapIcon.triangleAlert, size: 18 * k, color: c.destructive)
        else if (spinner)
          Spinner(size: 18 * k, color: c.mutedFg, stroke: 1.75),
        if (error || spinner) SizedBox(height: 10 * k),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 28 * 12.0714),
          child: Text(
            text,
            textAlign: TextAlign.center,
            style: TapText.sans(12.0714, height: 19.3, color: error ? c.fg2 : c.mutedFg),
          ),
        ),
        if (action != null) ...[SizedBox(height: 10 * k), action!],
      ],
    );
    return Container(
      constraints: BoxConstraints(minHeight: overlay ? 0 : 220 * k),
      height: fill || overlay ? double.infinity : null,
      alignment: Alignment.center,
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 24 * k),
      child: content,
    );
  }
}

/// 文字檔的內容（`.preview-text`）：等寬 12×縮放、行高 1.6，照字換行。
class SelectableRegionText extends StatelessWidget {
  const SelectableRegionText({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Text(
      text,
      style: TapText.mono(11.1429, height: 11.1429 * 1.6, color: c.fg),
    );
  }
}

/// 將語法高亮產出的巢狀 [TextSpan] 依換行符拆分，保留每段繼承的文字樣式，供逐行行號與目標行高亮使用。
List<List<TextSpan>> _splitTextSpanLines(TextSpan root) {
  final lines = <List<TextSpan>>[<TextSpan>[]];

  void walk(InlineSpan node, TextStyle? inherited) {
    if (node is! TextSpan) return;
    final style = inherited == null ? node.style : inherited.merge(node.style);
    final text = node.text;
    if (text != null && text.isNotEmpty) {
      var start = 0;
      for (var i = 0; i < text.length; i++) {
        if (text.codeUnitAt(i) == 10) {
          if (i > start) {
            lines.last.add(TextSpan(text: text.substring(start, i), style: style));
          }
          lines.add(<TextSpan>[]);
          start = i + 1;
        }
      }
      if (start < text.length) {
        lines.last.add(TextSpan(text: text.substring(start), style: style));
      }
    }
    final children = node.children;
    if (children != null) {
      for (final child in children) {
        walk(child, style);
      }
    }
  }

  walk(root, null);
  return lines;
}

/// 若外層尚未提供 [SelectionArea]（例如獨立預覽頁或右側欄），補一層不搶佔 Tab 順序的選取區。
class _PreviewSelectionHost extends StatefulWidget {
  const _PreviewSelectionHost({required this.child});

  final Widget child;

  @override
  State<_PreviewSelectionHost> createState() => _PreviewSelectionHostState();
}

class _PreviewSelectionHostState extends State<_PreviewSelectionHost> {
  final _focus = FocusNode(debugLabel: 'preview-selection', skipTraversal: true);

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (SelectionContainer.maybeOf(context) != null) return widget.child;
    return SelectionArea(focusNode: _focus, child: widget.child);
  }
}

/// 多行程式碼逐列選取時以換行符串接複製內容，避免多行併成一行。
class _LineJoinSelection extends StatefulWidget {
  const _LineJoinSelection({required this.child});

  final Widget child;

  @override
  State<_LineJoinSelection> createState() => _LineJoinSelectionState();
}

class _LineJoinSelectionState extends State<_LineJoinSelection> {
  final _delegate = _LineJoinDelegate();

  @override
  void dispose() {
    _delegate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SelectionContainer(delegate: _delegate, child: widget.child);
}

class _LineJoinDelegate extends StaticSelectionContainerDelegate {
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
