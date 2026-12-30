// 添加项目獨立分步頁：以線性步驟引導選擇伺服器、目錄（支援新建空資料夾）與名稱；既有專案維護留在側欄。
// 電腦為置中獨立對話框（寬 560），手機透過 showSheet 自右側滑入、佔滿畫面（不從底部彈出）。
// 流程由上而下三步：
// 1. 所在的机器（多台伺服器時出現，沿用 Segmented）
// 2. 选择文件夹（快捷入口「最近在 CLI 里用过」「Git 仓库」先排除已添加，每組最多 3 項收合「显示更多」；
//    目錄瀏覽器頂部為可點擊各層回上的麵包屑與點擊／編輯鈕切換手打路徑自動補全、「选择当前文件夹」與「新建文件夹」、
//    子目錄清單含「上一级」與「已添加」不可選但右側 40px 箭頭可進入子層）
// 3. 项目名称（預設帶資料夾名，手改後不再被覆蓋）
// 頁面底部固定列上方一行顯示「已选：…」（過長中間省略），下方為「取消」「保存项目」；
// 保存成功後於本頁顯示「已添加」與「完成」「在此项目开始会话」。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../logic/format.dart' show relativeTime;
import '../logic/new_session.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/cursor_blink.dart';
import '../ui/form.dart';
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/sheet.dart';
import '../ui/ui_scale.dart';
import 'directory_picker.dart' show DriveButtons;
import 'history_list.dart' show invalidateHistory;
import 'session/inspector_parts.dart' show InspIconButton;

/// 「添加项目」獨立頁完成後的回傳結果：`startSession` 為 true 表示使用者點擊「在此项目开始会话」。
typedef AddProjectOutcome = ({Project project, bool startSession});

/// 快捷入口每組預設顯示的上限，超出收合於「显示更多」。
const _shortcutPreviewCount = 3;

/// 目錄子項達到此數量起顯示即時過濾框，方便於大目錄快速定位。
const _dirFilterThreshold = 12;

/// 觸控操作最小目標（40px）；滑鼠操作沿用標準 `hitOf`。
double _touchHit(BuildContext context) => UiScale.touchOf(context) ? 40.0 : hitOf(context);

/// 打開「添加项目」獨立分步頁（電腦置中對話框，手機自右側滑入全螢幕）。
Future<AddProjectOutcome?> showAddProjectPage(
  BuildContext context, {
  required Workspace workspace,
  String? initialServer,
  int Function()? now,
}) => showSheet<AddProjectOutcome>(
  context,
  title: '添加项目',
  width: 560,
  builder: (context) => AddProjectPage(workspace: workspace, initialServer: initialServer, now: now),
);

/// 添加项目獨立分步頁主體。
class AddProjectPage extends StatefulWidget {
  const AddProjectPage({super.key, required this.workspace, this.initialServer, this.now});

  final Workspace workspace;

  /// 預設選中的伺服器 ID（null 代表本機）。
  final String? initialServer;

  /// 目前時間（毫秒）；未指定時使用 `clock.now()`，測試可注入 `testNow` 保持截圖穩定。
  final int Function()? now;

  @override
  State<AddProjectPage> createState() => _AddProjectPageState();
}

class _AddProjectPageState extends State<AddProjectPage> {
  /// 目前選中的伺服器 ID（null 代表本機，即第一台伺服器）。
  String? _serverId;

  /// 各伺服器已讀取的建議（鍵為伺服器識別字串），與進行中的請求（避免快速切換機器掉回 `/`）。
  final _suggestionsByServer = <String, DirSuggestions>{};
  final _suggestFutures = <String, Future<DirSuggestions>>{};

  /// 已讀取的目錄清單快取（鍵為 `$serverKey::$path`）。
  final _listings = <String, DirListing>{};
  final _readingDirs = <String>{};

  /// 目前正在瀏覽的目錄路徑。
  String _browsePath = '';
  String _browseError = '';

  /// 目前選中的資料夾絕對路徑（未選時為空字串）。
  final _path = TextEditingController();
  final _name = TextEditingController();
  final _nameFocus = FocusNode();
  var _nameDirty = false;

  /// 點擊頂部路徑列切換為手打／貼上路徑與自動補全（0.18 秒防抖）。
  var _editingPath = false;
  final _pathInput = TextEditingController();
  final _pathInputFocus = FocusNode();
  var _pathInputTyped = false;
  String _pathInputSettled = '';
  var _pathInputBusy = false;
  String _pathInputError = '';
  var _pathCommitSeq = 0;
  Timer? _pathDebounce;

  /// 快捷入口各組是否展開超過 3 項的其餘項目。
  var _recentExpanded = false;
  var _reposExpanded = false;

  /// 就地「新建文件夹」狀態與請求序號（防止建立中切換機器串台）。
  var _creatingFolder = false;
  final _newFolder = TextEditingController();
  var _creatingFolderBusy = false;
  String _newFolderError = '';
  var _newFolderSeq = 0;

  /// 大目錄內建即時過濾關鍵詞（切換目錄或機器時清空）。
  final _dirFilter = TextEditingController();
  final _dirFilterFocus = FocusNode();
  var _dirFilterQuery = '';

  /// 保存專案狀態。
  var _saving = false;
  String _saveError = '';

  /// 保存成功後的專案（非 null 時整頁切換為成功態）。
  Project? _created;
  String? _createdServerLabel;

  Workspace get _workspace => widget.workspace;
  ServerSpace? get _local => _workspace.spaces.firstOrNull;

  ServerSpace? _space(String? serverId) =>
      serverId == null ? _local : _workspace.spaces.where((space) => space.server.id == serverId).firstOrNull;

  String _serverKey(String? serverId) => serverId ?? '__local__';

  String _serverName(String? serverId) {
    if (serverId == null) return '本机';
    final name = _space(serverId)?.server.name ?? '';
    return name.isEmpty ? '其他服务器' : name;
  }

  /// 該伺服器上已加入為專案的正規化路徑集合（用來標示「已添加」且禁止重複選取）。
  Set<String> _addedPaths(ServerSpace? space) {
    if (space == null) return const {};
    return {for (final item in space.projects) normalizeDirPath(item.path)};
  }

  bool _isAdded(String path, Set<String> added) {
    final norm = normalizeDirPath(path);
    return norm.isNotEmpty && added.contains(norm);
  }

  int _nowMs() => (widget.now ?? () => clock.now().millisecondsSinceEpoch)();

  @override
  void initState() {
    super.initState();
    final initialSpace = _space(widget.initialServer);
    _serverId = initialSpace == null || initialSpace == _local ? null : initialSpace.server.id;
    _path.addListener(_onFormChanged);
    _name.addListener(_onFormChanged);
    _newFolder.addListener(_onNewFolderChanged);
    _pathInput.addListener(_onPathInputChanged);
    _dirFilter.addListener(_onDirFilterChanged);
    _workspace.addListener(_onWorkspaceChanged);
    unawaited(_initServer(_serverId));
  }

  @override
  void dispose() {
    _workspace.removeListener(_onWorkspaceChanged);
    _pathDebounce?.cancel();
    _path
      ..removeListener(_onFormChanged)
      ..dispose();
    _name
      ..removeListener(_onFormChanged)
      ..dispose();
    _nameFocus.dispose();
    _newFolder
      ..removeListener(_onNewFolderChanged)
      ..dispose();
    _pathInput
      ..removeListener(_onPathInputChanged)
      ..dispose();
    _pathInputFocus.dispose();
    _dirFilter
      ..removeListener(_onDirFilterChanged)
      ..dispose();
    _dirFilterFocus.dispose();
    super.dispose();
  }

  void _onDirFilterChanged() {
    if (!mounted) return;
    if (_dirFilterQuery != _dirFilter.text) setState(() => _dirFilterQuery = _dirFilter.text);
  }

  void _clearDirFilter() {
    if (_dirFilter.text.isEmpty && _dirFilterQuery.isEmpty) return;
    _dirFilter.clear();
    _dirFilterQuery = '';
  }

  void _onFormChanged() {
    if (mounted) setState(() {});
  }

  void _onNewFolderChanged() {
    if (!mounted) return;
    if (_newFolderError.isNotEmpty) {
      setState(() => _newFolderError = '');
    } else {
      setState(() {});
    }
  }

  /// 中轉伺服器的 `/info` 能力旗標晚到時，自動補初始化目前所選伺服器的目錄瀏覽區。
  void _onWorkspaceChanged() {
    if (!mounted || _created != null) return;
    final space = _space(_serverId);
    final key = _serverKey(_serverId);
    if (space != null &&
        space.capabilities['browse'] == true &&
        _browsePath.isEmpty &&
        !_suggestFutures.containsKey(key)) {
      unawaited(_initServer(_serverId));
    }
  }

  /// 切換或初始化指定伺服器：拉取 `/fs/suggest` 並自動打開家目錄（或 `/`）供瀏覽。
  Future<void> _initServer(String? serverId) async {
    final space = _space(serverId);
    if (space == null || space.capabilities['browse'] != true) return;
    final key = _serverKey(serverId);
    DirSuggestions suggestions;
    if (_suggestionsByServer.containsKey(key)) {
      suggestions = _suggestionsByServer[key]!;
    } else {
      final pending = _suggestFutures[key] ??= _fetchSuggestions(space, key);
      suggestions = await pending;
    }
    if (!mounted || _serverId != serverId) return;
    final startDir = suggestions.home.isNotEmpty ? suggestions.home : '/';
    if (_browsePath.isEmpty) {
      await _openDir(startDir);
    }
  }

  Future<DirSuggestions> _fetchSuggestions(ServerSpace space, String key) async {
    DirSuggestions found;
    try {
      found = DirSuggestions.fromJson(await space.api.get<Map<String, dynamic>>('/fs/suggest'));
    } catch (_) {
      found = const DirSuggestions();
    } finally {
      _suggestFutures.remove(key);
    }
    if (mounted) {
      setState(() => _suggestionsByServer[key] = found);
    } else {
      _suggestionsByServer[key] = found;
    }
    return found;
  }

  void _selectServer(String? serverId) {
    // 保存進行中禁止切換機器，避免專案已寫入卻把完成頁標籤或狀態切錯台。
    if (_saving || _serverId == serverId) return;
    _newFolderSeq++;
    _pathCommitSeq++;
    _pathDebounce?.cancel();
    setState(() {
      _serverId = serverId;
      _browsePath = '';
      _browseError = '';
      _editingPath = false;
      _pathInput.clear();
      _pathInputTyped = false;
      _pathInputSettled = '';
      _pathInputBusy = false;
      _pathInputError = '';
      _recentExpanded = false;
      _reposExpanded = false;
      _creatingFolder = false;
      _creatingFolderBusy = false;
      _newFolder.clear();
      _newFolderError = '';
      _clearDirFilter();
      _saveError = '';
      _path.clear();
      if (!_nameDirty) _name.clear();
    });
    unawaited(_initServer(serverId));
  }

  String _dirCacheKey(String? serverId, String path) => '${_serverKey(serverId)}::${normalizeDirPath(path)}';

  /// 預讀某層目錄至快取（供手打路徑自動補全使用，不改變目前瀏覽位置）。
  Future<void> _prefetchDir(String rawPath) async {
    final targetServer = _serverId;
    final space = _space(targetServer);
    if (space == null || space.capabilities['browse'] != true) return;
    final path = normalizeDirPath(rawPath);
    if (path.isEmpty) return;
    final cacheKey = _dirCacheKey(targetServer, path);
    if (_listings.containsKey(cacheKey) || _readingDirs.contains(cacheKey)) return;
    setState(() => _readingDirs.add(cacheKey));
    try {
      final listing = DirListing.fromJson(
        await space.api.get<Map<String, dynamic>>('/fs/list?path=${Uri.encodeQueryComponent(path)}'),
      );
      if (!mounted) return;
      setState(() => _listings[cacheKey] = listing);
    } catch (_) {
      // 補全預讀失敗靜默忽略，不覆蓋主瀏覽區的錯誤。
    } finally {
      if (mounted) setState(() => _readingDirs.remove(cacheKey));
    }
  }

  /// 打開並讀取指定目錄的子目錄清單。
  Future<void> _openDir(String rawPath, {bool force = false}) async {
    final targetServer = _serverId;
    final space = _space(targetServer);
    if (space == null || space.capabilities['browse'] != true) return;
    final path = normalizeDirPath(rawPath);
    if (path.isEmpty) return;
    // 瀏覽位置變更時取消進行中的手打路徑讀取，避免舊回應覆蓋較新的瀏覽操作。
    _cancelEditPath();
    final cacheKey = _dirCacheKey(targetServer, path);
    setState(() {
      _browsePath = path;
      _browseError = '';
      _creatingFolder = false;
      _newFolder.clear();
      _newFolderError = '';
      _clearDirFilter();
    });
    if (!force && _listings.containsKey(cacheKey)) return;
    if (_readingDirs.contains(cacheKey)) return;
    setState(() => _readingDirs.add(cacheKey));
    try {
      final listing = DirListing.fromJson(
        await space.api.get<Map<String, dynamic>>('/fs/list?path=${Uri.encodeQueryComponent(path)}'),
      );
      if (!mounted) return;
      setState(() {
        _listings[cacheKey] = listing;
        if (_serverId == targetServer && _browsePath == path) {
          _browsePath = normalizeDirPath(listing.path).isEmpty ? path : normalizeDirPath(listing.path);
          _listings[_dirCacheKey(targetServer, _browsePath)] = listing;
        }
      });
    } catch (error) {
      if (!mounted) return;
      if (_serverId == targetServer && _browsePath == path) {
        setState(() => _browseError = error is ApiError ? error.message : error.toString());
      }
    } finally {
      if (mounted) setState(() => _readingDirs.remove(cacheKey));
    }
  }

  /// 選中一個資料夾，並在未手動改名時帶入資料夾名稱。
  void _choosePath(String rawPath) {
    final path = normalizeDirPath(rawPath);
    if (path.isEmpty) return;
    // 使用者做出新的選擇時取消進行中的手打路徑讀取，防止舊回應回蓋新選擇。
    _cancelEditPath();
    _path.value = TextEditingValue(
      text: path,
      selection: TextSelection.collapsed(offset: path.length),
    );
    if (!_nameDirty) {
      final suggested = isAbsolutePath(path) && !isDriveRoot(path) ? basename(path) : '';
      _name.value = TextEditingValue(
        text: suggested,
        selection: TextSelection.collapsed(offset: suggested.length),
      );
    }
    setState(() => _saveError = '');
  }

  /// 點擊快捷入口（「最近在 CLI 里用过」「Git 仓库」）：跳到該位置並選中它。
  void _pickShortcut(String path) {
    _cancelEditPath();
    _choosePath(path);
    unawaited(_openDir(path));
  }

  /// 點擊路徑列進入手打／貼上路徑模式。
  void _beginEditPath() {
    final initial = _browsePath.isNotEmpty ? _browsePath : _path.text.trim();
    _pathDebounce?.cancel();
    _pathInput.value = TextEditingValue(
      text: initial,
      selection: TextSelection(baseOffset: 0, extentOffset: initial.length),
    );
    setState(() {
      _editingPath = true;
      _pathInputTyped = false;
      _pathInputSettled = initial;
      _pathInputBusy = false;
      _pathInputError = '';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _editingPath) _pathInputFocus.requestFocus();
    });
  }

  void _cancelEditPath() {
    _pathCommitSeq++;
    _pathDebounce?.cancel();
    if (!_editingPath) return;
    setState(() {
      _editingPath = false;
      _pathInputTyped = false;
      _pathInputSettled = '';
      _pathInputBusy = false;
      _pathInputError = '';
    });
  }

  void _onPathInputChanged() {
    if (!_editingPath) return;
    _pathDebounce?.cancel();
    _pathDebounce = Timer(const Duration(milliseconds: 180), () {
      if (!mounted || !_editingPath) return;
      final text = _pathInput.text;
      setState(() => _pathInputSettled = text);
      if (_pathInputTyped && isAbsolutePath(text)) {
        unawaited(_prefetchDir(completionParent(text)));
      }
    });
    if (mounted) {
      if (_pathInputError.isNotEmpty) {
        setState(() => _pathInputError = '');
      } else {
        setState(() {});
      }
    }
  }

  /// 提交手打路徑（Enter、點選補全候選或保存前自動套用）：僅接受絕對路徑或 `~` 路徑，先向後端驗證讀取成功後才選中並使用回傳正規化路徑。
  Future<bool> _commitPathInput([String? explicit]) async {
    final targetServer = _serverId;
    final space = _space(targetServer);
    if (space == null || _pathInputBusy) return false;
    final raw = (explicit ?? _pathInput.text).trim();
    final target = normalizeDirPath(raw);
    final isFullOrHome = isAbsolutePath(target) || isHomeRelativePath(target);
    if (target.isEmpty || !isFullOrHome) {
      setState(() => _pathInputError = '请输入完整路径');
      return false;
    }
    _pathDebounce?.cancel();
    final seq = ++_pathCommitSeq;
    setState(() {
      _pathInputBusy = true;
      _pathInputError = '';
    });
    try {
      final listing = DirListing.fromJson(
        await space.api.get<Map<String, dynamic>>('/fs/list?path=${Uri.encodeQueryComponent(target)}'),
      );
      if (!mounted || _serverId != targetServer || _pathCommitSeq != seq) return false;
      final resolved = normalizeDirPath(listing.path).isEmpty ? target : normalizeDirPath(listing.path);
      setState(() {
        _listings[_dirCacheKey(targetServer, resolved)] = listing;
        _browsePath = resolved;
        _browseError = '';
        _editingPath = false;
        _pathInputTyped = false;
        _pathInputSettled = '';
        _pathInputBusy = false;
        _pathInputError = '';
        _creatingFolder = false;
        _newFolder.clear();
        _newFolderError = '';
        _clearDirFilter();
      });
      _choosePath(resolved);
      return true;
    } catch (error) {
      if (!mounted || _serverId != targetServer || _pathCommitSeq != seq) return false;
      final message = error is ApiError && error.message.trim().isNotEmpty ? error.message.trim() : '无法读取该文件夹';
      setState(() => _pathInputError = message);
      return false;
    } finally {
      if (mounted && _pathCommitSeq == seq) setState(() => _pathInputBusy = false);
    }
  }

  /// 在目前瀏覽位置建立空資料夾（`POST /browse/mkdir`），成功後刷新清單並選中新資料夾。
  Future<void> _submitNewFolder() async {
    final targetServer = _serverId;
    final space = _space(targetServer);
    if (space == null || _creatingFolderBusy || _browsePath.isEmpty) return;
    final problem = newFolderNameProblem(_newFolder.text);
    if (problem != null) {
      setState(() => _newFolderError = problem);
      return;
    }
    final parent = _browsePath;
    final folderName = _newFolder.text.trim();
    final seq = ++_newFolderSeq;
    setState(() {
      _creatingFolderBusy = true;
      _newFolderError = '';
    });
    try {
      final response = await space.api.post<Map<String, dynamic>>('/browse/mkdir', {
        'parent': parent,
        'name': folderName,
      });
      // 等待途中若已切換伺服器，丟棄舊機器的建立結果，避免跨機串台。
      if (!mounted || _serverId != targetServer || _newFolderSeq != seq) return;
      final createdPath = response['path'] is String && (response['path'] as String).isNotEmpty
          ? normalizeDirPath(response['path'] as String)
          : normalizeDirPath(joinPath(parent, folderName));
      setState(() {
        _creatingFolder = false;
        _newFolder.clear();
        _newFolderError = '';
      });
      // 選中新建立的空資料夾；若仍停在原目錄則重新讀取使其立刻出現在清單中，否則僅清掉舊快取。
      _choosePath(createdPath);
      if (_browsePath == parent) {
        await _openDir(parent, force: true);
      } else {
        _listings.remove(_dirCacheKey(targetServer, parent));
      }
    } catch (error) {
      if (!mounted || _serverId != targetServer || _newFolderSeq != seq) return;
      setState(() => _newFolderError = error is ApiError ? error.message : error.toString());
    } finally {
      if (mounted && _newFolderSeq == seq) setState(() => _creatingFolderBusy = false);
    }
  }

  bool _hasUnconfirmedPathInput(Set<String> added, String selectedNorm) {
    if (!_editingPath || !_pathInputTyped || _pathInputError.isNotEmpty) return false;
    final candidate = normalizeDirPath(_pathInput.text.trim());
    final validPrefix = isAbsolutePath(candidate) || isHomeRelativePath(candidate);
    if (candidate.isEmpty || !validPrefix || candidate == selectedNorm) return false;
    return !_isAdded(candidate, added);
  }

  Future<void> _saveProject() async {
    final targetServer = _serverId;
    final space = _space(targetServer);
    if (space == null || _saving || _creatingFolder || _pathInputBusy) return;
    // 點擊保存前若有未確認的手寫路徑，先向後端驗證並套用，再繼續保存。
    if (_editingPath && _pathInputTyped && _pathInput.text.trim().isNotEmpty) {
      final applied = await _commitPathInput();
      if (!applied || !mounted || _serverId != targetServer) return;
    }
    final added = _addedPaths(space);
    if (_isAdded(_path.text, added)) {
      setState(() => _saveError = '该文件夹已添加为项目');
      return;
    }
    if (projectProblem(_path.text, _name.text) case final problem?) {
      setState(() => _saveError = problem);
      return;
    }
    setState(() {
      _saving = true;
      _saveError = '';
    });
    try {
      final req = projectRequest(_path.text, _name.text);
      final created = await space.createProject(name: req.name, path: req.path);
      invalidateHistory();
      if (!mounted) return;
      setState(() {
        _created = created;
        _createdServerLabel = _workspace.spaces.length > 1 ? _serverName(targetServer) : null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _saveError = error is ApiError ? error.message : error.toString());
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => DefaultTextStyle.merge(
    style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
    child: ListenableBuilder(listenable: _workspace, builder: (context, _) => _content(context)),
  );

  Widget _content(BuildContext context) {
    final created = _created;
    if (created != null) return _successView(context, created);
    return _stepsView(context);
  }

  /// 保存成功後的同一頁完成視圖：顯示「已添加」並提供「完成」與「在此项目开始会话」。
  Widget _successView(BuildContext context, Project created) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final media = MediaQuery.of(context);
    final bottom = mobile ? math.max(20.0, media.viewPadding.bottom) : 20 * k;
    return Padding(
      padding: EdgeInsets.fromLTRB(20 * k, 28 * k, 20 * k, bottom),
      child: Column(
        mainAxisSize: mobile ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (mobile) const Spacer(flex: 1),
          Center(
            child: Container(
              width: 44 * k,
              height: 44 * k,
              decoration: BoxDecoration(
                color: c.success.withValues(alpha: 0.14),
                shape: BoxShape.circle,
                border: Border.all(color: c.success.withValues(alpha: 0.4)),
              ),
              child: Center(
                child: TapIconView(TapIcon.check, size: 22 * k, color: c.success, stroke: 2.2),
              ),
            ),
          ),
          SizedBox(height: 14 * k),
          Text(
            '已添加',
            textAlign: TextAlign.center,
            style: TapText.sans(16.5, height: 22.0, weight: FontWeight.w600, color: c.fg),
          ),
          SizedBox(height: 6 * k),
          Text(
            '项目已保存，可以在此项目开始新会话。',
            textAlign: TextAlign.center,
            style: TapText.sans(12.5, height: 18.0, color: c.mutedFg),
          ),
          SizedBox(height: 18 * k),
          Container(
            padding: EdgeInsets.all(14 * k),
            decoration: BoxDecoration(
              color: c.surface,
              border: Border.all(color: c.border),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                Row(
                  spacing: 8 * k,
                  children: [
                    TapIconView(TapIcon.folder, size: 16 * k, color: c.brand),
                    Expanded(
                      child: Text(
                        created.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(13.5, height: 19.5, weight: FontWeight.w600, color: c.fg),
                      ),
                    ),
                    if (_createdServerLabel != null)
                      Container(
                        padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
                        decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(4 * k)),
                        child: Text(_createdServerLabel!, style: TapText.sans(10.5, height: 15.0, color: c.mutedFg)),
                      ),
                  ],
                ),
                Text(
                  created.path,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.mono(11.5, height: 16.5, color: c.mutedFg),
                ),
              ],
            ),
          ),
          if (mobile) const Spacer(flex: 2) else SizedBox(height: 24 * k),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8 * k,
            runSpacing: 8 * k,
            children: [
              TapButton(
                label: '完成',
                onPressed: () => Navigator.of(context).pop((project: created, startSession: false)),
              ),
              TapButton(
                label: '在此项目开始会话',
                icon: TapIcon.arrowRight,
                primary: true,
                onPressed: () => Navigator.of(context).pop((project: created, startSession: true)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 三步線性表單視圖。
  Widget _stepsView(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final media = MediaQuery.of(context);
    final keyboard = mobile ? media.viewInsets.bottom : 0.0;
    final bottomPad = !mobile
        ? 14 * k
        : keyboard > 0
        ? 10.0
        : math.max(14.0, media.viewPadding.bottom);

    final spaces = _workspace.spaces;
    final multiServer = spaces.length > 1;
    final space = _space(_serverId);
    final added = _addedPaths(space);
    final canBrowse = space?.capabilities['browse'] == true;
    final canCreateFolder = space?.capabilities['browseCreate'] == true;
    final selectedNorm = normalizeDirPath(_path.text);
    final selectedAlreadyAdded = _isAdded(selectedNorm, added);
    final hasPendingPath = _hasUnconfirmedPathInput(added, selectedNorm);
    final canSave =
        !_saving &&
        !_creatingFolder &&
        !_pathInputBusy &&
        (hasPendingPath || (!selectedAlreadyAdded && projectProblem(_path.text, _name.text) == null));

    var stepIndex = 0;
    int nextStep() => ++stepIndex;

    final formColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 18 * k,
      children: [
        if (multiServer)
          _StepBlock(
            number: nextStep(),
            title: '所在的机器',
            child: Opacity(
              opacity: _saving ? 0.55 : 1.0,
              child: AbsorbPointer(
                absorbing: _saving,
                child: Segmented<String?>(
                  label: '项目所在的机器',
                  items: [
                    for (final item in spaces)
                      SegmentItem(
                        value: item == _local ? null : item.server.id,
                        title: item == _local ? '本机' : _serverName(item.server.id),
                      ),
                  ],
                  value: _serverId,
                  onSelect: _selectServer,
                ),
              ),
            ),
          ),
        _StepBlock(
          number: nextStep(),
          title: '选择文件夹',
          child: canBrowse && space != null
              ? _folderBrowserSection(
                  context,
                  space: space,
                  added: added,
                  selectedNorm: selectedNorm,
                  canCreateFolder: canCreateFolder,
                )
              : _manualPathSection(context, multiServer: multiServer, selectedAlreadyAdded: selectedAlreadyAdded),
        ),
        _StepBlock(
          number: nextStep(),
          title: '项目名称',
          child: Semantics(
            label: '项目名称',
            textField: true,
            child: FieldBox(
              controller: _name,
              focus: _nameFocus,
              placeholder: isAbsolutePath(selectedNorm) && !isDriveRoot(selectedNorm)
                  ? basename(selectedNorm)
                  : '例如：官网',
              maxLength: 100,
              onChanged: (value) {
                _nameDirty = value.trim().isNotEmpty;
              },
              onSubmitted: (_) {
                if (canSave) unawaited(_saveProject());
              },
            ),
          ),
        ),
        if (_saveError.isNotEmpty) FormError(_saveError),
      ],
    );

    // 底部固定操作列：上方一行「已选：…」（過長中間省略，始終可見），下方為「取消」「保存项目」。
    final footer = Container(
      padding: EdgeInsets.fromLTRB(20 * k, 10 * k, 20 * k, bottomPad),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          _selectedBar(context, selectedNorm, alreadyAdded: selectedAlreadyAdded),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8 * k,
            children: [
              TapButton(label: '取消', onPressed: _saving ? null : () => Navigator.of(context).pop()),
              TapButton(
                label: _saving ? '正在保存…' : '保存项目',
                primary: true,
                busy: _saving,
                onPressed: canSave ? () => unawaited(_saveProject()) : null,
              ),
            ],
          ),
        ],
      ),
    );

    if (mobile) {
      return Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(20 * k, 16 * k, 20 * k, 16 * k),
                child: formColumn,
              ),
            ),
            footer,
          ],
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Flexible(
          child: SingleChildScrollView(padding: EdgeInsets.fromLTRB(20 * k, 16 * k, 20 * k, 16 * k), child: formColumn),
        ),
        footer,
      ],
    );
  }

  /// 舊後端尚未支援 `/fs/list` 時的降級手動路徑輸入。
  Widget _manualPathSection(BuildContext context, {required bool multiServer, required bool selectedAlreadyAdded}) {
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        LabeledField(
          label: multiServer ? '所选机器上的文件夹' : '执行主机上的文件夹',
          controller: _path,
          mono: true,
          placeholder: '/home/you/code/site',
          onChanged: (text) {
            if (!_nameDirty) {
              final norm = normalizeDirPath(text);
              _name.text = isAbsolutePath(norm) && !isDriveRoot(norm) ? basename(norm) : '';
            }
            if (_saveError.isNotEmpty) setState(() => _saveError = '');
          },
        ),
        if (selectedAlreadyAdded) const FormError('该文件夹已添加为项目'),
      ],
    );
  }

  /// 支援 `/fs/list` 的第二步：快捷入口（「最近在 CLI 里用过」「Git 仓库」，各最多 3 個＋「显示更多」）＋目錄瀏覽器。
  Widget _folderBrowserSection(
    BuildContext context, {
    required ServerSpace space,
    required Set<String> added,
    required String selectedNorm,
    required bool canCreateFolder,
  }) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final key = _serverKey(_serverId);
    final suggestions = _suggestionsByServer[key] ?? const DirSuggestions();
    // 先排除已加入為專案的路徑，避免「最近在 CLI 里用过」整排都是已添加項目。
    final shown = suggestions.shown(added);
    final recentAll = shown.recent;
    final reposAll = shown.repos;
    final recentVisible = _recentExpanded ? recentAll : recentAll.take(_shortcutPreviewCount).toList();
    final reposVisible = _reposExpanded ? reposAll : reposAll.take(_shortcutPreviewCount).toList();
    final now = _nowMs();

    final cacheKey = _dirCacheKey(_serverId, _browsePath);
    final listing = _browsePath.isEmpty ? null : _listings[cacheKey];
    final loading = _browsePath.isNotEmpty && _readingDirs.contains(cacheKey);
    final crumbs = pathBreadcrumbs(_browsePath);
    final currentAdded = _browsePath.isNotEmpty && _isAdded(_browsePath, added);
    final currentSelected = _browsePath.isNotEmpty && selectedNorm == _browsePath;

    final completing = _editingPath && _pathInputTyped && isAbsolutePath(_pathInputSettled);
    final completions = completing
        ? completionsOf(
            _listings[_dirCacheKey(_serverId, completionParent(_pathInputSettled))],
            settled: _pathInputSettled,
            value: _pathInput.text,
          )
        : const <DirEntry>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [
        if (recentAll.isNotEmpty)
          _ShortcutGroup(
            title: '最近在 CLI 里用过',
            hasMore: recentAll.length > _shortcutPreviewCount,
            expanded: _recentExpanded,
            totalCount: recentAll.length,
            onToggleMore: () => setState(() => _recentExpanded = !_recentExpanded),
            children: [
              for (final item in recentVisible)
                _ShortcutRow(
                  icon: TapIcon.history,
                  name: item.name,
                  path: item.path,
                  selected: selectedNorm == normalizeDirPath(item.path),
                  trailing: item.lastUsed == null ? null : relativeTime(item.lastUsed!, now),
                  onTap: () => _pickShortcut(item.path),
                ),
            ],
          ),
        if (reposAll.isNotEmpty)
          _ShortcutGroup(
            title: 'Git 仓库',
            hasMore: reposAll.length > _shortcutPreviewCount,
            expanded: _reposExpanded,
            totalCount: reposAll.length,
            onToggleMore: () => setState(() => _reposExpanded = !_reposExpanded),
            children: [
              for (final item in reposVisible)
                _ShortcutRow(
                  icon: TapIcon.folderGit2,
                  name: item.name,
                  path: item.path,
                  selected: selectedNorm == normalizeDirPath(item.path),
                  onTap: () => _pickShortcut(item.path),
                ),
            ],
          ),
        // 目錄瀏覽框：頂部固定位置麵包屑（可切換為手打路徑自動補全）、「选择当前文件夹」與「新建文件夹」；下方為子資料夾清單。
        Container(
          decoration: BoxDecoration(
            color: c.surface,
            border: Border.all(color: c.border),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 頂部固定列：目前位置麵包屑（點擊切換手打路徑與自動補全）＋ 选择当前文件夹 ＋ 新建文件夹。
              Container(
                padding: EdgeInsets.fromLTRB(10 * k, 8 * k, 8 * k, 8 * k),
                decoration: BoxDecoration(
                  color: c.bg,
                  border: Border(bottom: BorderSide(color: c.border)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6 * k,
                  children: [
                    if (_editingPath)
                      _pathEditorRow(context, suggestions: suggestions, completions: completions)
                    else
                      Row(
                        spacing: 6 * k,
                        children: [
                          TapIconView(TapIcon.folderOpen, size: 14 * k, color: c.mutedFg),
                          Expanded(
                            child: crumbs.isEmpty
                                ? GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: _beginEditPath,
                                    child: Padding(
                                      padding: EdgeInsets.symmetric(vertical: 4 * k),
                                      child: Text(
                                        loading ? '正在读取文件夹…' : '点击输入文件夹路径',
                                        style: TapText.mono(11.5, height: 16.5, color: c.mutedFg),
                                      ),
                                    ),
                                  )
                                : _BreadcrumbBar(
                                    crumbs: crumbs,
                                    onTap: (path) => unawaited(_openDir(path)),
                                    onEditPath: _beginEditPath,
                                  ),
                          ),
                          InspIconButton(
                            icon: TapIcon.pencil,
                            label: '输入路径',
                            size: 15,
                            width: UiScale.touchOf(context) ? 40 : null,
                            height: UiScale.touchOf(context) ? 40 : null,
                            onTap: _beginEditPath,
                          ),
                        ],
                      ),
                    Row(
                      spacing: 6 * k,
                      children: [
                        if (_browsePath.isNotEmpty)
                          TapButton(
                            label: currentAdded
                                ? '当前文件夹已添加'
                                : currentSelected
                                ? '已选当前文件夹'
                                : '选择当前文件夹',
                            icon: currentSelected ? TapIcon.check : TapIcon.folder,
                            small: true,
                            iconSize: 13 * k,
                            onPressed: currentAdded || currentSelected ? null : () => _choosePath(_browsePath),
                          ),
                        const Spacer(),
                        if (canCreateFolder && _browsePath.isNotEmpty)
                          TapButton(
                            label: '新建文件夹',
                            icon: TapIcon.folderPlus,
                            small: true,
                            iconSize: 13.5 * k,
                            onPressed: _creatingFolderBusy
                                ? null
                                : () => setState(() {
                                    _creatingFolder = !_creatingFolder;
                                    _newFolderError = '';
                                    if (!_creatingFolder) _newFolder.clear();
                                  }),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              // 就地「新建文件夹」輸入列（不另開對話框）。
              if (_creatingFolder && canCreateFolder)
                Container(
                  padding: EdgeInsets.all(10 * k),
                  decoration: BoxDecoration(
                    color: c.muted.withValues(alpha: 0.55),
                    border: Border(bottom: BorderSide(color: c.border)),
                  ),
                  child: Focus(
                    canRequestFocus: false,
                    skipTraversal: true,
                    onKeyEvent: (_, event) {
                      if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
                        setState(() {
                          _creatingFolder = false;
                          _newFolder.clear();
                          _newFolderError = '';
                        });
                        return KeyEventResult.handled;
                      }
                      return KeyEventResult.ignored;
                    },
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 8 * k,
                      children: [
                        LabeledField(
                          label: '新建文件夹',
                          controller: _newFolder,
                          placeholder: '输入文件夹名称',
                          autofocus: true,
                          maxLength: 120,
                          onSubmitted: (_) => unawaited(_submitNewFolder()),
                        ),
                        if (_newFolderError.isNotEmpty) FormError(_newFolderError),
                        Row(
                          spacing: 6 * k,
                          children: [
                            Expanded(
                              child: Text('请先创建或取消新建文件夹', style: TapText.sans(11.0, height: 15.5, color: c.mutedFg)),
                            ),
                            TapButton(
                              label: '取消',
                              small: true,
                              onPressed: _creatingFolderBusy
                                  ? null
                                  : () => setState(() {
                                      _creatingFolder = false;
                                      _newFolder.clear();
                                      _newFolderError = '';
                                    }),
                            ),
                            TapButton(
                              label: _creatingFolderBusy ? '正在创建…' : '创建',
                              primary: true,
                              small: true,
                              busy: _creatingFolderBusy,
                              onPressed: _creatingFolderBusy ? null : () => unawaited(_submitNewFolder()),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              // 大目錄即時過濾框（子目錄數達到門檻時顯示）。
              if (listing != null && listing.entries.length >= _dirFilterThreshold)
                Container(
                  padding: EdgeInsets.fromLTRB(8 * k, 6 * k, 8 * k, 6 * k),
                  decoration: BoxDecoration(
                    color: c.bg,
                    border: Border(bottom: BorderSide(color: c.border)),
                  ),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _dirFilterFocus.requestFocus,
                    child: Container(
                      height: 32 * k,
                      padding: EdgeInsets.symmetric(horizontal: 8 * k),
                      decoration: BoxDecoration(
                        color: c.surface,
                        border: Border.all(color: c.border, width: k),
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: Row(
                        spacing: 6 * k,
                        children: [
                          TapIconView(TapIcon.search, size: 13.5 * k, color: c.mutedFg),
                          Expanded(
                            child: Semantics(
                              label: '筛选当前目录',
                              textField: true,
                              child: CupertinoTextField(
                                cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                                controller: _dirFilter,
                                focusNode: _dirFilterFocus,
                                placeholder: '筛选子文件夹（共 ${listing.entries.length} 项）…',
                                padding: EdgeInsets.zero,
                                decoration: null,
                                cursorColor: c.brand,
                                style: TapText.sans(11.6, height: 16.5, color: c.fg),
                                placeholderStyle: TapText.sans(11.6, height: 16.5, color: c.mutedFg),
                              ),
                            ),
                          ),
                          if (_dirFilterQuery.isNotEmpty)
                            TouchHitPad(
                              minWidth: 36,
                              minHeight: 36,
                              child: FocusTap(
                                onTap: () => setState(_clearDirFilter),
                                radius: TapSizes.radiusSm * k,
                                unit: k,
                                child: Semantics(
                                  button: true,
                                  label: '清除目录筛选',
                                  excludeSemantics: true,
                                  onTap: () => setState(_clearDirFilter),
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () => setState(_clearDirFilter),
                                    child: Padding(
                                      padding: EdgeInsets.all(4 * k),
                                      child: TapIconView(TapIcon.x, size: 13 * k, color: c.mutedFg),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              // 子資料夾清單區（含「上一级」與子資料夾列）。
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: 240 * k, minHeight: 72 * k),
                child: _browseError.isNotEmpty
                    ? Padding(
                        padding: EdgeInsets.all(12 * k),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 8 * k,
                          children: [
                            FormError(_browseError),
                            Align(
                              alignment: Alignment.centerLeft,
                              child: TapButton(
                                label: '重试',
                                small: true,
                                onPressed: () => unawaited(_openDir(_browsePath, force: true)),
                              ),
                            ),
                          ],
                        ),
                      )
                    : listing == null
                    ? Padding(
                        padding: EdgeInsets.all(14 * k),
                        child: Row(
                          spacing: 8 * k,
                          children: [
                            Expanded(
                              child: Text(
                                loading ? '正在读取文件夹…' : '暂无子文件夹',
                                style: TapText.sans(12, height: 17.5, color: c.mutedFg),
                              ),
                            ),
                            if (!loading && _browsePath.isEmpty)
                              TapButton(label: '打开根目录', small: true, onPressed: () => unawaited(_openDir('/'))),
                          ],
                        ),
                      )
                    : Builder(
                        builder: (context) {
                          final filterQ = _dirFilterQuery.trim().toLowerCase();
                          final entries = filterQ.isEmpty
                              ? listing.entries
                              : [
                                  for (final entry in listing.entries)
                                    if (entry.name.toLowerCase().contains(filterQ)) entry,
                                ];
                          return SingleChildScrollView(
                            padding: EdgeInsets.all(4 * k),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 2 * k,
                              children: [
                                // Windows 的執行內核有好幾個磁碟時在這裡切換；「上一级」只走到這個磁碟的根目錄。
                                if (listing.roots.length > 1)
                                  DriveButtons(
                                    roots: listing.roots,
                                    current: listing.path,
                                    onOpen: loading ? null : (root) => unawaited(_openDir(root)),
                                  ),
                                if (listing.parent case final parent?)
                                  _FolderRow(
                                    icon: TapIcon.arrowUp,
                                    title: '上一级',
                                    label: '上一级',
                                    muted: true,
                                    onTap: loading ? null : () => unawaited(_openDir(parent)),
                                  ),
                                for (final entry in entries)
                                  _FolderRow(
                                    icon: entry.git ? TapIcon.folderGit2 : TapIcon.folder,
                                    title: entry.name,
                                    label: entry.name,
                                    git: entry.git,
                                    added: _isAdded(entry.path, added),
                                    selected: selectedNorm == normalizeDirPath(entry.path),
                                    onTap: _isAdded(entry.path, added) ? null : () => _choosePath(entry.path),
                                    onEnter: () => unawaited(_openDir(entry.path)),
                                  ),
                                if (listing.entries.isEmpty)
                                  Padding(
                                    padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 12 * k),
                                    child: Text('无子文件夹', style: TapText.sans(11.6, height: 17.0, color: c.mutedFg)),
                                  )
                                else if (entries.isEmpty)
                                  Padding(
                                    padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 12 * k),
                                    child: Text('未找到匹配的文件夹', style: TapText.sans(11.6, height: 17.0, color: c.mutedFg)),
                                  ),
                                if (listing.truncated)
                                  Padding(
                                    padding: EdgeInsets.all(6 * k),
                                    child: const FormNote([('文件夹较多，只列出前 500 个。', false)]),
                                  ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 頂部手打路徑輸入框與自動補全清單（沿用 `completionsOf` 與 `completionParent`）。
  Widget _pathEditorRow(
    BuildContext context, {
    required DirSuggestions suggestions,
    required List<DirEntry> completions,
  }) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
          _cancelEditPath();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 4 * k,
            children: [
              Expanded(
                child: Semantics(
                  label: '输入文件夹路径',
                  textField: true,
                  child: FieldBox(
                    controller: _pathInput,
                    focus: _pathInputFocus,
                    mono: true,
                    autofocus: true,
                    placeholder: suggestions.home.isNotEmpty
                        ? '${suggestions.home}${pathSeparator(suggestions.home)}…'
                        : '/home/you/code/site',
                    onChanged: (_) => _pathInputTyped = true,
                    onSubmitted: (_) => unawaited(_commitPathInput()),
                  ),
                ),
              ),
              InspIconButton(
                icon: TapIcon.check,
                label: '前往路径',
                size: 16,
                busy: _pathInputBusy,
                width: UiScale.touchOf(context) ? 40 : null,
                height: UiScale.touchOf(context) ? 40 : null,
                onTap: _pathInputBusy ? null : () => unawaited(_commitPathInput()),
              ),
              InspIconButton(
                icon: TapIcon.x,
                label: '取消输入路径',
                size: 16,
                width: UiScale.touchOf(context) ? 40 : null,
                height: UiScale.touchOf(context) ? 40 : null,
                onTap: _cancelEditPath,
              ),
            ],
          ),
          if (_pathInputError.isNotEmpty) FormError(_pathInputError),
          if (completions.isNotEmpty)
            Semantics(
              label: '补全',
              container: true,
              explicitChildNodes: true,
              child: Container(
                padding: EdgeInsets.all(4 * k),
                decoration: BoxDecoration(
                  color: c.surface,
                  border: Border.all(color: c.border),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 2 * k,
                  children: [
                    for (final entry in completions)
                      _CompletionRow(
                        icon: entry.git ? TapIcon.folderGit2 : TapIcon.folder,
                        path: entry.path,
                        onTap: () => unawaited(_commitPathInput(entry.path)),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 固定於底部列按鈕上方的單行狀態條：過長路徑採中間省略，已添加時提示原因。
  Widget _selectedBar(BuildContext context, String selectedNorm, {required bool alreadyAdded}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final hasSelection = selectedNorm.isNotEmpty;
    if (alreadyAdded && hasSelection) {
      return Semantics(
        liveRegion: true,
        label: '该文件夹已添加为项目：$selectedNorm',
        excludeSemantics: true,
        child: Row(
          spacing: 6 * k,
          children: [
            Text(
              '该文件夹已添加为项目',
              style: TapText.sans(11.6, height: 16.5, weight: FontWeight.w500, color: c.destructive),
            ),
            Expanded(
              child: _MiddleEllipsisPath(
                path: selectedNorm,
                style: TapText.mono(11.2, height: 16.5, color: c.mutedFg),
              ),
            ),
          ],
        ),
      );
    }
    return Semantics(
      label: hasSelection ? '已选：$selectedNorm' : '尚未选择文件夹',
      excludeSemantics: true,
      child: Row(
        spacing: 6 * k,
        children: [
          Text(
            hasSelection ? '已选：' : '尚未选择文件夹',
            style: TapText.sans(
              11.8,
              height: 16.5,
              weight: hasSelection ? FontWeight.w500 : FontWeight.w400,
              color: hasSelection ? c.brand : c.mutedFg,
            ),
          ),
          if (hasSelection)
            Expanded(
              child: _MiddleEllipsisPath(
                path: selectedNorm,
                style: TapText.mono(11.5, height: 16.5, color: c.fg),
              ),
            ),
        ],
      ),
    );
  }
}

/// 單行路徑文字，依實際可用寬度自動在中間以省略號縮短，保留開頭與末尾資料夾名稱。
class _MiddleEllipsisPath extends StatelessWidget {
  const _MiddleEllipsisPath({required this.path, required this.style});

  final String path;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        String display = path;
        if (maxWidth.isFinite && maxWidth > 0) {
          bool fits(String text) {
            final painter = TextPainter(
              text: TextSpan(text: text, style: style),
              maxLines: 1,
              textDirection: direction,
              textScaler: scaler,
            );
            try {
              painter.layout();
              return painter.width <= maxWidth;
            } finally {
              painter.dispose();
            }
          }

          if (!fits(path)) {
            var lo = 4;
            var hi = path.length - 1;
            var best = 4;
            while (lo <= hi) {
              final mid = (lo + hi) >> 1;
              if (fits(middleEllipsis(path, mid))) {
                best = mid;
                lo = mid + 1;
              } else {
                hi = mid - 1;
              }
            }
            display = middleEllipsis(path, best);
          }
        }
        return Text(display, maxLines: 1, softWrap: false, overflow: TextOverflow.clip, style: style);
      },
    );
  }
}

/// 分步標題區塊：圓形步驟編號＋標題＋內容。
class _StepBlock extends StatelessWidget {
  const _StepBlock({required this.number, required this.title, required this.child});

  final int number;
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        Semantics(
          header: true,
          label: '第 $number 步，$title',
          excludeSemantics: true,
          child: Row(
            spacing: 7 * k,
            children: [
              Container(
                width: 18 * k,
                height: 18 * k,
                decoration: BoxDecoration(color: c.brand.withValues(alpha: 0.14), shape: BoxShape.circle),
                alignment: Alignment.center,
                child: Text(
                  '$number',
                  style: TapText.mono(10.8, height: 14.0, weight: FontWeight.w600, color: c.brand),
                ),
              ),
              Text(
                title,
                style: TapText.sans(12.2, height: 17.5, weight: FontWeight.w600, color: c.fg),
              ),
            ],
          ),
        ),
        child,
      ],
    );
  }
}

/// 可橫向捲動的逐層麵包屑路徑列：放得下時靠左對齊，過長時自動捲至最右；點擊空白處切換為手打路徑。
class _BreadcrumbBar extends StatefulWidget {
  const _BreadcrumbBar({required this.crumbs, required this.onTap, required this.onEditPath});

  final List<({String label, String path})> crumbs;
  final ValueChanged<String> onTap;
  final VoidCallback onEditPath;

  @override
  State<_BreadcrumbBar> createState() => _BreadcrumbBarState();
}

class _BreadcrumbBarState extends State<_BreadcrumbBar> {
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scrollToEnd();
  }

  @override
  void didUpdateWidget(_BreadcrumbBar old) {
    super.didUpdateWidget(old);
    if (old.crumbs.length != widget.crumbs.length ||
        (widget.crumbs.isNotEmpty && old.crumbs.lastOrNull?.path != widget.crumbs.last.path)) {
      _scrollToEnd();
    }
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final max = _scroll.position.maxScrollExtent;
      if (max > 0) _scroll.jumpTo(max);
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return LayoutBuilder(
      builder: (context, constraints) => GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: widget.onEditPath,
        child: SingleChildScrollView(
          controller: _scroll,
          scrollDirection: Axis.horizontal,
          child: ConstrainedBox(
            constraints: BoxConstraints(minWidth: constraints.maxWidth.isFinite ? constraints.maxWidth : 0),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < widget.crumbs.length; i++) ...[
                  if (i > 0)
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: 1 * k),
                      child: TapIconView(TapIcon.chevronRight, size: 12 * k, color: c.mutedFg),
                    ),
                  _BreadcrumbItem(
                    label: widget.crumbs[i].label,
                    current: i == widget.crumbs.length - 1,
                    onTap: i == widget.crumbs.length - 1
                        ? widget.onEditPath
                        : () => widget.onTap(widget.crumbs[i].path),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _BreadcrumbItem extends StatefulWidget {
  const _BreadcrumbItem({required this.label, required this.current, required this.onTap});

  final String label;
  final bool current;
  final VoidCallback onTap;

  @override
  State<_BreadcrumbItem> createState() => _BreadcrumbItemState();
}

class _BreadcrumbItemState extends State<_BreadcrumbItem> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final minHeight = touch ? _touchHit(context) : 26 * k;
    final text = Text(
      widget.label,
      style: TapText.mono(
        11.4,
        height: 16.5,
        weight: widget.current ? FontWeight.w600 : FontWeight.w400,
        color: widget.current ? (_hover ? c.brand : c.fg) : (_hover ? c.brand : c.mutedFg),
      ),
    );
    return FocusTap(
      onTap: widget.onTap,
      radius: 4 * k,
      unit: k,
      child: Semantics(
        button: true,
        label: widget.current ? '当前文件夹 ${widget.label}，点击输入路径' : '返回 ${widget.label}',
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: minHeight, minWidth: touch ? 32 : 0),
              padding: EdgeInsets.symmetric(horizontal: touch ? 6 : 4 * k),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: _hover && !touch ? c.muted : null,
                borderRadius: BorderRadius.circular(4 * k),
              ),
              child: text,
            ),
          ),
        ),
      ),
    );
  }
}

/// 補全清單的一列（等寬路徑，支援滑鼠點擊與鍵盤 FocusTap）。
class _CompletionRow extends StatefulWidget {
  const _CompletionRow({required this.icon, required this.path, required this.onTap});

  final TapIcon icon;
  final String path;
  final VoidCallback onTap;

  @override
  State<_CompletionRow> createState() => _CompletionRowState();
}

class _CompletionRowState extends State<_CompletionRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lit = _hover && !UiScale.touchOf(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        button: true,
        label: widget.path,
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: rowOf(context)),
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 4 * k),
              decoration: BoxDecoration(
                color: lit ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  TapIconView(widget.icon, size: 14 * k, color: c.mutedFg),
                  Expanded(
                    child: Text(
                      widget.path,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.mono(11.4, height: 16.5, color: c.fg),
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

/// 第二步上方的快捷分組（「最近在 CLI 里用过」「Git 仓库」），超過 3 項收合於「显示更多」。
class _ShortcutGroup extends StatelessWidget {
  const _ShortcutGroup({
    required this.title,
    required this.children,
    required this.hasMore,
    required this.expanded,
    required this.totalCount,
    required this.onToggleMore,
  });

  final String title;
  final List<Widget> children;
  final bool hasMore;
  final bool expanded;
  final int totalCount;
  final VoidCallback onToggleMore;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [
        Text(
          title,
          style: TapText.sans(11.0, height: 16.0, weight: FontWeight.w500, color: c.mutedFg),
        ),
        Container(
          padding: EdgeInsets.all(4 * k),
          decoration: BoxDecoration(
            color: c.surface,
            border: Border.all(color: c.border),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 2 * k,
            children: [
              ...children,
              if (hasMore)
                _ShowMoreRow(
                  label: expanded ? '收起' : '显示更多',
                  semanticLabel: expanded ? '收起$title' : '显示更多$title（共 $totalCount 项）',
                  expanded: expanded,
                  onTap: onToggleMore,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ShowMoreRow extends StatefulWidget {
  const _ShowMoreRow({required this.label, required this.semanticLabel, required this.expanded, required this.onTap});

  final String label;
  final String semanticLabel;
  final bool expanded;
  final VoidCallback onTap;

  @override
  State<_ShowMoreRow> createState() => _ShowMoreRowState();
}

class _ShowMoreRowState extends State<_ShowMoreRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lit = _hover && !UiScale.touchOf(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        button: true,
        label: widget.semanticLabel,
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: UiScale.touchOf(context) ? _touchHit(context) : 30 * k),
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 4 * k),
              decoration: BoxDecoration(
                color: lit ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 4 * k,
                children: [
                  Text(
                    widget.label,
                    style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w500, color: c.brand),
                  ),
                  TapIconView(widget.expanded ? TapIcon.chevronUp : TapIcon.chevronDown, size: 13 * k, color: c.brand),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ShortcutRow extends StatefulWidget {
  const _ShortcutRow({
    required this.icon,
    required this.name,
    required this.path,
    required this.selected,
    required this.onTap,
    this.trailing,
  });

  final TapIcon icon;
  final String name;
  final String path;
  final bool selected;
  final VoidCallback onTap;
  final String? trailing;

  @override
  State<_ShortcutRow> createState() => _ShortcutRowState();
}

class _ShortcutRowState extends State<_ShortcutRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lit = widget.selected || (_hover && !UiScale.touchOf(context));
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        button: true,
        selected: widget.selected,
        label: widget.name,
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: rowOf(context)),
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
              decoration: BoxDecoration(
                color: widget.selected ? c.brandSoft : (lit ? c.muted : null),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              foregroundDecoration: widget.selected
                  ? BoxDecoration(
                      border: Border.all(color: c.brand.withValues(alpha: 0.6)),
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    )
                  : null,
              child: Row(
                spacing: 8 * k,
                children: [
                  TapIconView(widget.icon, size: 15 * k, color: widget.selected ? c.brand : c.mutedFg),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          widget.name,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(12.5, height: 18.0, weight: FontWeight.w500, color: c.fg),
                        ),
                        Text(
                          widget.path,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.mono(10.6, height: 15.5, color: c.mutedFg),
                        ),
                      ],
                    ),
                  ),
                  if (widget.selected)
                    TapIconView(TapIcon.check, size: 14 * k, color: c.brand, stroke: 2)
                  else if (widget.trailing != null)
                    Text(widget.trailing!, style: TapText.sans(10.6, height: 15.5, color: c.mutedFg)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 子資料夾清單的一列：點擊列選中該資料夾（已添加者點擊改進入子目錄瀏覽），桌面雙擊直接進入下一層，右側箭頭亦可進入下一層。
class _FolderRow extends StatefulWidget {
  const _FolderRow({
    required this.icon,
    required this.title,
    required this.label,
    this.git = false,
    this.added = false,
    this.selected = false,
    this.muted = false,
    this.onTap,
    this.onEnter,
  });

  final TapIcon icon;
  final String title;
  final String label;
  final bool git;
  final bool added;
  final bool selected;
  final bool muted;
  final VoidCallback? onTap;
  final VoidCallback? onEnter;

  @override
  State<_FolderRow> createState() => _FolderRowState();
}

class _FolderRowState extends State<_FolderRow> {
  var _hover = false;
  DateTime? _lastTap;

  void _handleRowTap(BuildContext context) {
    if (widget.added) {
      widget.onEnter?.call();
      return;
    }
    widget.onTap?.call();
    // 桌面端連續雙擊（380ms 內）直接進入子目錄，保留單擊 0ms 選中響應。
    if (!UiScale.touchOf(context) && widget.onEnter != null) {
      final now = DateTime.now();
      if (_lastTap != null && now.difference(_lastTap!) < const Duration(milliseconds: 380)) {
        _lastTap = null;
        widget.onEnter!();
        return;
      }
      _lastTap = now;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final selectable = widget.onTap != null && !widget.added;
    final interactive = selectable || (widget.added && widget.onEnter != null);
    final lit = interactive && (widget.selected || (_hover && !UiScale.touchOf(context)));
    final onActivate = interactive ? () => _handleRowTap(context) : null;
    return Row(
      spacing: 4 * k,
      children: [
        Expanded(
          child: FocusTap(
            onTap: onActivate,
            enabled: interactive,
            radius: TapSizes.radiusSm * k,
            unit: k,
            child: Semantics(
              button: true,
              enabled: interactive,
              selected: widget.selected,
              label: widget.added ? '${widget.label}，已添加' : widget.label,
              hint: widget.added && widget.onEnter != null ? '点击进入子目录' : null,
              excludeSemantics: true,
              onTap: onActivate,
              child: MouseRegion(
                cursor: interactive ? SystemMouseCursors.click : SystemMouseCursors.basic,
                onEnter: (_) => setState(() => _hover = true),
                onExit: (_) => setState(() => _hover = false),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onActivate,
                  child: Opacity(
                    opacity: widget.added ? 0.72 : 1.0,
                    child: Container(
                      constraints: BoxConstraints(minHeight: rowOf(context)),
                      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 4 * k),
                      decoration: BoxDecoration(
                        color: widget.selected ? c.brandSoft : (lit ? c.muted : null),
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      foregroundDecoration: widget.selected
                          ? BoxDecoration(
                              border: Border.all(color: c.brand.withValues(alpha: 0.6)),
                              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                            )
                          : null,
                      child: Row(
                        spacing: 8 * k,
                        children: [
                          TapIconView(widget.icon, size: 15 * k, color: widget.selected ? c.brand : c.mutedFg),
                          Expanded(
                            child: Text(
                              widget.title,
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(
                                12.8,
                                height: 18.5,
                                weight: widget.selected ? FontWeight.w500 : FontWeight.w400,
                                color: widget.muted ? c.mutedFg : c.fg,
                              ),
                            ),
                          ),
                          if (widget.added)
                            _AddedBadge()
                          else ...[
                            if (widget.git) Text('Git', style: TapText.mono(10.5, height: 15.0, color: c.mutedFg)),
                            if (widget.selected) TapIconView(TapIcon.check, size: 14 * k, color: c.brand, stroke: 2),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        if (widget.onEnter != null)
          // 觸屏至少 40px，滑鼠 32px。
          InspIconButton(
            icon: TapIcon.chevronRight,
            label: '进入 ${widget.title}',
            size: 16,
            width: UiScale.touchOf(context) ? 40 : null,
            height: UiScale.touchOf(context) ? 40 : null,
            onTap: widget.onEnter,
          ),
      ],
    );
  }
}

class _AddedBadge extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
      decoration: BoxDecoration(
        color: c.muted,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(4 * k),
      ),
      child: Text('已添加', style: TapText.sans(10.4, height: 14.5, color: c.mutedFg)),
    );
  }
}
