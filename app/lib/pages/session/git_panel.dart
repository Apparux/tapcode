// 右側欄的「Git」（對應 IntelliJ 的 Git log 工具視窗）。對應 web/src/GitPanel.tsx 與 git.css 的 .git-bar、.git-branch-button、
// .git-tool、.git-filter、.git-commit*、.git-graph、.git-ref*、.git-detail*：
// - 上面一列是分支（點了打開分支選單，branch_menu.dart）、获取、拉取、推送與「⋯」。推送先在按鈕下面看要推送的提交；拉取要選
//   合併或變基、獲取與拉取失敗時，也在按鈕下面的選單裡接著做（git_menus.dart）。「⋯」是贮藏、取消贮藏、中止、刷新。
// - 下面一列選看哪些分支的提交（全部、当前、本地、远程），或搜尋說明、作者、hash（打字停下 300 毫秒才查）。
// - 提交圖：左邊是線道（logic/git_graph.dart；搜尋的結果不連續，只畫點），右邊是分支與標籤的小膠囊、說明（手機第二行是
//   作者與時間）。一批 200 個，捲到底再讀下一批。長按、右鍵打開提交的選單（复制哈希、新建分支、标签、签出、拣选、还原、重置）。
// - 點一個提交看它的說明、作者、時間、hash（點了複製）、父提交與改了的檔案，再點檔案看 diff；「⋯」是同一個提交選單。
// - 分支列下面是 PR 與 CI 的那一條（pull_request.dart）。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../logic/diff.dart';
import '../../logic/format.dart' show relativeTime;
import '../../logic/git.dart';
import '../../logic/git_errors.dart';
import '../../logic/git_graph.dart';
import '../../logic/inspector.dart';
import '../../platform/open_url.dart';
import '../../state/git_feed.dart';
import '../../state/git_runner.dart';
import '../../state/prefs.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/context_menu.dart' show BrowserContextMenuGuard;
import '../../ui/controls.dart' show Spinner, TapTextButton, TouchHitPad, mix;
import '../../ui/cursor_blink.dart';
import '../../ui/drop_menu.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/git_notice.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/page_sheet.dart';
import '../../ui/pull_up.dart';
import '../../ui/sheet.dart';
import '../../ui/ui_scale.dart';
import 'branch_menu.dart';
import 'commit_box.dart' show GitErrorView, WorkingNote;
import 'diff_view.dart';
import 'git_menus.dart';
import 'inspector_parts.dart';
import '../../platform/text_input.dart';
import 'pull_request.dart';

/// 一批讀多少個提交。
const _page = 200;

const _scopes = [(LogScope.all, '全部'), (LogScope.current, '当前'), (LogScope.local, '本地'), (LogScope.remote, '远程')];

/// 每列的高度、每條線道的寬度、最多畫幾條線道：電腦一行，手機兩行、圖窄一點。
typedef _Sizes = ({double row, double lane, int lanes});
const _Sizes _panelSizes = (row: 30, lane: 12, lanes: 10);
const _Sizes _sheetSizes = (row: 54, lane: 10, lanes: 6);

/// 線道的顏色（git.css 的 --lane-1…7，照 oklch 換成 sRGB；--lane-0 是品牌色）。分支依出現順序輪流用。
const _lanesLight = [0xff389560, 0xff2d86c8, 0xffc77434, 0xffae5ea8, 0xff1c989e, 0xff90923b, 0xffc6585d];
const _lanesDark = [0xff60bb83, 0xff5eaceb, 0xffe59b5b, 0xffd285cb, 0xff5dbcc1, 0xffb5b76a, 0xffeb817f];

Color _laneColor(BuildContext context, int color) {
  final index = color % 8;
  if (index == 0) return TapTheme.colorsOf(context).brand;
  return Color((TapTheme.of(context).dark ? _lanesDark : _lanesLight)[index - 1]);
}

/// 提交時間照這台裝置所在的時區（網頁端的 Intl.DateTimeFormat('zh-SG', 年月日、兩位數的時分、24 小時制）：CLDR 的
/// zh_Hans_SG 寫「2026年11月14日 03:06」（Chromium 與 Node 量過；跟 logic/format.dart 的「10-1」同一份 SG 的寫法，
/// 「2026/11/14」是 zh-CN 的）。
String commitDate(int at) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  String two(int value) => value.toString().padLeft(2, '0');
  return '${date.year}年${date.month}月${date.day}日 ${two(date.hour)}:${two(date.minute)}';
}

class GitPanel extends StatefulWidget {
  const GitPanel({
    super.key,
    required this.space,
    required this.session,
    required this.agent,
    required this.git,
    required this.view,
    required this.sheet,
    required this.working,
    required this.onView,
    required this.onChanges,
    required this.onMissing,
    this.onFillComposer,
    this.readOnly = false,
    this.split = false,
    this.onSplit,
    this.prefs,
    this.notice,
  });

  final ValueChanged<String>? onFillComposer;
  final bool readOnly;

  final ServerSpace space;
  final String session;
  final String agent;
  final GitFeed? git;
  final InspectorView view;
  final bool sheet;
  final bool working;
  final bool split;

  /// 電腦上看提交裡的 diff 時的「左右对照」開關。
  final ValueChanged<bool>? onSplit;
  final Prefs? prefs;
  final ValueChanged<InspectorView Function(InspectorView view)> onView;

  /// 打開「改动」：處理衝突，或（compose）寫提交說明。
  final void Function({bool compose}) onChanges;
  final ValueChanged<String> onMissing;

  /// 頂列下面的提示（共享副本的來源有新版本時的「更新」）；沒有時是 null。
  final Widget? notice;

  @override
  State<GitPanel> createState() => _GitPanelState();
}

class _GitPanelState extends State<GitPanel> {
  late final _runner = GitRunner(widget.space, widget.session, widget.git);
  late final _scroll = ScrollController(initialScrollOffset: recallScroll(widget.session, _scrollKey));

  /// 一批一批的提交（提交圖的線道照批次快取）。
  List<List<LogCommit>> _pages = const [];
  List<List<({String hash, List<String> parents})>> _graphPages = const [];
  final _graph = GraphCache();
  List<GraphRow>? _rows;
  var _more = false;
  var _loading = false;
  var _request = 0;
  Object? _error;
  int? _revision;

  /// 搜尋列開著沒有、正在打的字（停下 300 毫秒才查）。
  late var _searching = widget.view.logQuery.isNotEmpty;
  late final _draft = TextEditingController(text: widget.view.logQuery);
  final _searchFocus = FocusNode();
  Timer? _debounce;

  /// 頂欄按鈕底下的選單要畫的那一層（拉取要選合併或變基、獲取與拉取失敗）；長按、右鍵的那個提交。
  DropLevel? _pop;

  /// [_pop] 是表單樣子的一層（失敗的說明，網頁端 `.context-menu.is-form`：固定寬，Tab 在這一層裡移動、不收起）；拉取的
  /// 選擇是一般的選單項目（Tab 收起）。
  var _popForm = false;
  final _fetchMenu = DropMenuHandle();
  final _pullMenu = DropMenuHandle();
  final _commitMenu = DropMenuHandle();
  ({String hash, String subject})? _menuCommit;

  /// 打開的提交與它的 diff。
  CommitDetail? _detail;
  Object? _detailError;
  ({String text, bool truncated})? _diff;
  String? _diffError;
  var _copied = false;
  var _diffWrap = true;
  final _detailSelectionFocus = FocusNode(debugLabel: 'git-detail-selection', skipTraversal: true);

  String get _scrollKey => 'git:${widget.view.logScope.name}:${widget.view.logQuery}';

  late final _menus = _menusOf(GitItemLook.context);

  GitMenus _menusOf(GitItemLook look) => GitMenus(
    space: widget.space,
    session: widget.session,
    runner: _runner,
    working: widget.working,
    agent: widget.agent,
    onChanges: ({bool compose = false}) => widget.onChanges(compose: compose),
    onCommit: (hash) => widget.onView((view) => view.patch(commit: hash, commitFile: null)),
    onOpenPullRequest: () {
      widget.onView((view) => view.patch(commit: null, commitFile: null));
      if (_scroll.hasClients) _scroll.jumpTo(0);
    },
    prefs: widget.prefs,
    context: () => context,
    look: look,
  );

  @override
  void initState() {
    super.initState();
    widget.git?.addListener(_changed);
    _runner.addListener(_changed);
    _searchFocus.addListener(_changed);
    _scroll.addListener(() {
      if (!_scroll.hasClients) return;
      rememberScroll(widget.session, _scrollKey, _scroll.offset);
      if (_more && !_loading && _scroll.position.extentAfter < 30 * 30) _load(more: true);
    });
    _load();
    _loadDetail();
  }

  @override
  void didUpdateWidget(GitPanel old) {
    super.didUpdateWidget(old);
    if (old.git != widget.git) {
      old.git?.removeListener(_changed);
      widget.git?.addListener(_changed);
      _runner.feed = widget.git;
    }
    if (old.view.commit != widget.view.commit) _loadDetail();
    if (old.view.commitFile != widget.view.commitFile) _loadDiff();
    // 換範圍或搜尋：從頂端看起。
    if (old.view.logScope != widget.view.logScope || old.view.logQuery != widget.view.logQuery) {
      if (_scroll.hasClients) _scroll.jumpTo(0);
      _load();
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    widget.git?.removeListener(_changed);
    _runner.dispose();
    _scroll.dispose();
    _draft.dispose();
    _searchFocus.dispose();
    _detailSelectionFocus.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    // 改動變了（提交、切分支、拉取…）：提交圖跟著重讀。
    if (widget.git != null && _revision != null && widget.git!.revision != _revision) _load();
    setState(() {});
  }

  String get _base => gitBase(widget.session);

  int get _count => _pages.fold(0, (sum, page) => sum + page.length);

  Future<void> _load({bool more = false}) async {
    final request = ++_request;
    _loading = true;
    _revision = widget.git?.revision;
    final scope = widget.view.logScope;
    final query = widget.view.logQuery;
    try {
      final skip = more ? _count : 0;
      final json = await gitGet<Map<String, dynamic>>(
        widget.space,
        '$_base/log?scope=${scope.name}&skip=$skip&limit=$_page'
        '${query.isEmpty ? '' : '&query=${Uri.encodeQueryComponent(query)}'}',
      );
      if (!mounted || request != _request) return;
      final list = [
        for (final item in json['commits'] as List? ?? const [])
          if (item is Map) LogCommit.fromJson(item.cast<String, dynamic>()),
      ];
      final graph = [for (final commit in list) (hash: commit.hash, parents: commit.parents)];
      setState(() {
        _pages = more ? [..._pages, list] : [list];
        _graphPages = more ? [..._graphPages, graph] : [graph];
        // 搜尋的結果不連續，不畫線，只畫點。
        _rows = query.isEmpty ? _graph.layout(_graphPages) : null;
        _more = json['more'] == true;
        _error = null;
      });
    } catch (error) {
      if (mounted && request == _request) setState(() => _error = error);
    } finally {
      if (request == _request) _loading = false;
    }
  }

  Future<void> _loadDetail() async {
    final hash = widget.view.commit;
    setState(() {
      _detail = null;
      _detailError = null;
      _copied = false;
    });
    if (hash == null) return;
    try {
      final json = await gitGet<Map<String, dynamic>>(widget.space, '$_base/commits/$hash');
      if (mounted && widget.view.commit == hash) setState(() => _detail = CommitDetail.fromJson(json));
    } catch (error) {
      if (mounted && widget.view.commit == hash) setState(() => _detailError = error);
    }
    _loadDiff();
  }

  Future<void> _loadDiff() async {
    final hash = widget.view.commit;
    final path = widget.view.commitFile;
    setState(() {
      _diff = null;
      _diffError = null;
    });
    if (hash == null || path == null) return;
    try {
      final json = await gitGet<Map<String, dynamic>>(
        widget.space,
        '$_base/commits/$hash/diff?path=${Uri.encodeQueryComponent(path)}',
      );
      if (mounted && widget.view.commitFile == path) {
        setState(() => _diff = (text: json['text'] as String? ?? '', truncated: json['truncated'] == true));
      }
    } catch (error) {
      if (mounted) setState(() => _diffError = '$error');
    }
  }

  /// 工具列的获取、拉取：做完了提示；拉取要選合併或變基、失敗時，在按鈕下面的選單裡接著做。
  Future<void> _runBar(GitTask task, DropMenuHandle menu) async {
    try {
      final done = await _runner.run(task.action, task.body, task.label);
      if (!mounted) return;
      if (done.choice != null) {
        setState(() {
          _pop = _menus.pull(done.choice!);
          _popForm = false;
        });
        menu.open();
      } else {
        _menus.announce(done);
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _pop = _menus.failed(task, error);
        _popForm = true;
      });
      menu.open();
    }
  }

  /// 打字停下 300 毫秒才查。
  void _typed(String text) {
    _debounce?.cancel();
    final value = text.trim();
    if (value == widget.view.logQuery) return;
    _debounce = Timer(const Duration(milliseconds: 300), () {
      if (mounted) widget.onView((view) => view.patch(logQuery: value));
    });
  }

  void _clearSearch() {
    _debounce?.cancel();
    _draft.clear();
    widget.onView((view) => view.patch(logQuery: ''));
    setState(() => _searching = false);
  }

  /// 手機：分支選單是佔滿畫面的一頁。
  void _openBranches(GitStatus status) {
    final menus = _menusOf(GitItemLook.sheet);
    showPageSheet<void>(
      context,
      title: '分支',
      builder: (page) => ListenableBuilder(
        listenable: Listenable.merge([widget.git]),
        builder: (context, _) {
          final json = widget.git?.status;
          return LevelsPage(
            title: '分支',
            // `.git-sheet` 的 sheet-body 左右 20，選單內容上面 10。
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
            onClose: () => Navigator.of(page).maybePop(),
            builder: (context, levels) => BranchMenu(
              menus: menus,
              levels: levels,
              status: json == null ? status : GitStatus.fromJson(json),
              sheet: true,
            ),
          );
        },
      ),
    );
  }

  /// 提交的動作：新建分支、標籤是選單裡的表單，簽出先在選單裡確認，重置在下一層選模式。
  List<Widget> _commitActions(DropLevels levels, GitStatus? status, ({String hash, String subject}) commit) {
    final hash = commit.hash;
    final short = shortHash(hash);
    final branch = status?.branch ?? '当前分支';
    final menus = _menus;
    return [
      GitMenuItem(
        icon: TapIcon.copy,
        label: '复制哈希',
        hint: short,
        onTap: () => levels.choose(() async {
          await Clipboard.setData(ClipboardData(text: hash));
          if (mounted) showGitNotice(context, '已复制 $short');
        }),
      ),
      GitMenuItem(
        icon: TapIcon.gitBranchPlus,
        label: '从这里新建分支…',
        separated: true,
        chevron: true,
        onTap: () => levels.push(menus.branchForm(start: hash, note: '以 $short 作为最后一个提交')),
      ),
      GitMenuItem(icon: TapIcon.tag, label: '新建标签…', chevron: true, onTap: () => levels.push(menus.tagForm(hash))),
      GitMenuItem(
        icon: TapIcon.gitCommitHorizontal,
        label: '签出此提交…',
        onTap: () => menus.confirm(
          levels,
          GitTask(GitDoing.detach, 'detach', {'hash': hash}),
          text: '签出 $short？将进入游离 HEAD：在此处的新提交不属于任何分支，切换前请先新建分支。',
          action: '签出',
          danger: false,
        ),
      ),
      GitMenuItem(
        icon: TapIcon.cherry,
        label: '拣选',
        hint: '到 $branch',
        separated: true,
        run: () => menus.attempt(GitTask(GitDoing.cherryPick, 'cherryPick', {'hash': hash}), levels),
      ),
      GitMenuItem(
        icon: TapIcon.undo2,
        label: '还原提交',
        run: () => menus.attempt(GitTask(GitDoing.revert, 'revert', {'hash': hash}), levels),
      ),
      GitMenuItem(
        icon: TapIcon.rewind,
        label: '将 $branch 重置到这里…',
        separated: true,
        chevron: true,
        onTap: () => levels.push(
          DropLevel(
            title: '重置 $branch',
            builder: (context, levels) {
              GitTask reset(String mode) => GitTask(GitDoing.reset, 'reset', {'hash': hash, 'mode': mode});
              return ListenableBuilder(
                listenable: _runner,
                builder: (context, _) => AbsorbPointer(
                  absorbing: _runner.busy != null,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      GitMenuLead('重置到 $short ${commit.subject}'),
                      for (final item in resetModes)
                        if (item.mode != 'hard')
                          GitMenuItem(
                            label: item.label,
                            note: item.description,
                            run: () => menus.attempt(reset(item.mode), levels),
                          ),
                      // --hard 會丟掉改動：收在最後一列「其他重置方式…」的下一層，點了再確認。
                      GitMenuItem(
                        label: '其他重置方式…',
                        separated: true,
                        chevron: true,
                        onTap: () => levels.push(
                          DropLevel(
                            title: '其他重置方式',
                            builder: (context, levels) => GitMenuItem(
                              label: '${resetModes.last.label}…',
                              note: resetModes.last.description,
                              danger: true,
                              onTap: () => menus.confirm(
                                levels,
                                reset('hard'),
                                text: '丢弃 $short 之后的所有改动（包括尚未提交的），并将 $branch 重置到这里？此操作无法恢复。',
                                action: '丢弃改动并重置',
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    ];
  }

  Widget _menuColumn(List<Widget> children) =>
      Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: children);

  /// 頂欄获取、拉取、推送底下的選單（網頁端 GitPanel 的 `below`，ActionMenu 從按鈕往下拉）：照右鍵選單畫，左上角在按鈕的
  /// 左下角往下 4；下面放不下時往上翻（底邊在按鈕上面 4），右邊放不下時貼著畫面右緣。
  ({double x, double y, double? flipY}) _below(Rect anchor) {
    final k = cssPx(context);
    return (x: anchor.left, y: anchor.bottom + 4 * k, flipY: anchor.top - 4 * k);
  }

  /// 一打開就在的那一層（網頁端 ContextMenu 的 `start`）：上面一列只有置中的標題（沒有返回）；表單樣子的一層（推送、
  /// 未完成）照 `.context-menu.is-form` 固定 min(320, 畫面寬 − 16) 寬。
  Widget _startLevel(BuildContext context, String title, Widget body, {bool form = false}) {
    final k = cssPx(context);
    final column = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LevelHead(back: '', title: title, onBack: null),
        body,
      ],
    );
    if (!form) return column;
    // 選單本身有 1 的框與 4 的內距。
    final width = math.min(320 * k, MediaQuery.sizeOf(context).width - 16 * k) - 10 * k;
    return SizedBox(width: width, child: column);
  }

  @override
  Widget build(BuildContext context) {
    final json = widget.git?.status;
    final status = json == null ? null : GitStatus.fromJson(json);
    final view = widget.view;
    if (view.commit != null) {
      return view.commitFile != null ? _fileDiff(view) : _commitDetail(status, view);
    }
    final k = cssPx(context);
    if (status == null) {
      // 還沒讀到 git 狀態時，頂端的提示照樣看得到（共享副本的「更新」不靠 git 狀態）。
      final notice = widget.notice;
      if (notice == null) return const EmptyNote('正在读取 git 状态…');
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(height: 8 * k),
          notice,
          const EmptyNote('正在读取 git 状态…'),
        ],
      );
    }
    final c = TapTheme.colorsOf(context);
    final sheet = widget.sheet;
    final sizes = sheet ? _sheetSizes : _panelSizes;
    final bottom = sheet ? MediaQuery.viewPaddingOf(context).bottom : 0.0;
    final commits = [for (final page in _pages) ...page];
    final rows = _rows;
    var lanes = 1;
    if (rows != null) {
      for (final row in rows) {
        if (row.width > lanes) lanes = row.width;
      }
    }
    if (lanes > sizes.lanes) lanes = sizes.lanes;
    final query = view.logQuery;
    return LayoutBuilder(
      builder: (context, box) {
        final width = box.maxWidth / k;
        final busy = _runner.busy;
        final operation = status.operation;
        return Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _bar(status, width > 440, busy),
                if (widget.working)
                  Padding(
                    padding: EdgeInsets.fromLTRB(10 * k, 2 * k, 10 * k, 6 * k),
                    child: WorkingNote(agent: widget.agent),
                  ),
                ?widget.notice,
                // PR 與 CI（用伺服器上的 gh）。
                PullLoader(
                  space: widget.space,
                  session: widget.session,
                  git: widget.git,
                  builder: (context, info, reload) => PullStrip(
                    info: info,
                    status: status,
                    runner: _runner,
                    onReload: reload,
                    onLink: (url) => openUrl(context, url),
                    openCreateToken: view.openPullCreate,
                    onConsumeCreateToken: () => widget.onView(
                      (current) => current.openPullCreate == 0 ? current : current.patch(openPullCreate: 0),
                    ),
                    onFillComposer: widget.onFillComposer,
                    readOnly: widget.readOnly,
                  ),
                ),
                if (operation != null)
                  Padding(
                    padding: EdgeInsets.fromLTRB(10 * k, 0, 10 * k, 6 * k),
                    child: _Pressable(
                      label: '${_operationName(operation)}，在「改动」里处理',
                      onTap: () => widget.onChanges(),
                      child: Container(
                        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
                        decoration: BoxDecoration(
                          color: mix(c.destructive, 0.08, const Color(0x00000000)),
                          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                _operationName(operation),
                                style: TapText.sans(11.6071, height: 17.4107, color: c.destructive),
                              ),
                            ),
                            SizedBox(width: 8 * k),
                            Text(
                              '在「改动」里处理',
                              style: TapText.sans(
                                11.1429,
                                height: 16.7143,
                                color: c.destructive,
                              ).copyWith(decoration: TextDecoration.underline, decorationColor: c.destructive),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                _filter(view),
                Expanded(
                  child: _error != null && commits.isEmpty
                      ? Padding(
                          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                          child: Align(
                            alignment: Alignment.topCenter,
                            child: GitErrorView(error: _error!, doing: GitDoing.fetch),
                          ),
                        )
                      : commits.isEmpty
                      ? EmptyNote(
                          _loading
                              ? '正在读取提交…'
                              : query.isNotEmpty
                              ? '没有符合的提交。'
                              : '还没有提交。',
                        )
                      : ListView.builder(
                          controller: _scroll,
                          padding: EdgeInsets.fromLTRB(4 * k, 2 * k, 4 * k, bottom > 16 ? bottom : 16 * k),
                          itemExtent: sizes.row * k,
                          itemCount: commits.length + (_more ? 1 : 0),
                          itemBuilder: (context, index) {
                            if (index == commits.length) {
                              return Center(
                                child: Text(
                                  '正在读取更早的提交…',
                                  style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                                ),
                              );
                            }
                            final commit = commits[index];
                            return _CommitRow(
                              key: ValueKey(commit.hash),
                              commit: commit,
                              row: rows != null && index < rows.length ? rows[index] : null,
                              lanes: lanes,
                              sizes: sizes,
                              head: commit.hash == status.head,
                              sheet: sheet,
                              author: width > 440,
                              onOpen: () => widget.onView((view) => view.patch(commit: commit.hash, commitFile: null)),
                              onMenu: (at) {
                                setState(() => _menuCommit = (hash: commit.hash, subject: commit.subject));
                                _commitMenu.open(at);
                              },
                            );
                          },
                        ),
                ),
              ],
            ),
            // 長按、右鍵那個提交的選單：一個就夠（位置照手指或游標）。
            Positioned(
              left: 0,
              top: 0,
              child: DropMenu(
                handle: _commitMenu,
                contextMenu: true,
                anchor: (open, toggle) => const SizedBox.shrink(),
                builder: (context, levels) =>
                    _menuColumn(_menuCommit == null ? const [] : _commitActions(levels, status, _menuCommit!)),
              ),
            ),
          ],
        );
      },
    );
  }

  String _operationName(GitOperation operation) {
    final what = switch (operation.kind) {
      'merge' => '正在合并',
      'rebase' => '正在变基',
      'cherry-pick' => '正在拣选',
      _ => '正在还原',
    };
    final subject = operation.subject;
    return subject == null || subject.isEmpty ? what : '$what $subject';
  }

  /// 上面一列（`.git-bar`）：分支、获取、拉取、推送、「⋯」；右側欄窄時工具只留圖示。
  Widget _bar(GitStatus status, bool labels, String? busy) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final detached = status.branch == null;
    Widget branchButton(VoidCallback onTap) => _Pressable(
      label: '分支：${status.branch ?? status.head ?? '没有提交'}',
      onTap: onTap,
      child: Container(
        height: 28 * 13 / 14,
        padding: EdgeInsets.fromLTRB(9 * k, 0, 8 * k, 0),
        decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            TapIconView(detached ? TapIcon.gitCommitHorizontal : TapIcon.gitBranch, size: 15 * k, color: c.fg2),
            SizedBox(width: 5 * k),
            Flexible(
              child: Text(
                status.branch ?? (status.head != null ? shortHash(status.head!) : '没有提交'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.mono(11.1429, height: 16.7, color: c.fg),
              ),
            ),
            if (status.ahead > 0) ...[
              SizedBox(width: 5 * k),
              Text(
                '↑${status.ahead}',
                style: TapText.sans(11.1429, height: 16.7, weight: FontWeight.w500, color: c.fg2),
              ),
            ],
            if (status.behind > 0) ...[
              SizedBox(width: 5 * k),
              Text(
                '↓${status.behind}',
                style: TapText.sans(11.1429, height: 16.7, weight: FontWeight.w500, color: c.fg2),
              ),
            ],
            SizedBox(width: 5 * k),
            TapIconView(TapIcon.chevronDown, size: 12 * k, stroke: 2, color: c.mutedFg),
          ],
        ),
      ),
    );
    // 获取、拉取的結果（拉取要選合併或變基、失敗時）：一打開就在那一層（網頁端 ActionMenu 的 start）。拉取的選擇是一般的
    // 選單項目，失敗的說明照表單的寬。
    final pop = _pop;
    Widget popBody(BuildContext context, DropLevels levels) => pop == null
        ? const SizedBox(width: 1, height: 1)
        : _startLevel(context, pop.title, pop.builder(context, levels), form: _popForm);
    final operation = status.operation;
    return Container(
      constraints: BoxConstraints(minHeight: 44 * k),
      padding: EdgeInsets.fromLTRB(10 * k, 0, 6 * k, 0),
      child: Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: widget.sheet
                  ? branchButton(() => _openBranches(status))
                  // 電腦：按鈕旁的浮層（寬 22rem）。
                  : DropMenu(
                      left: true,
                      back: '分支',
                      anchor: (open, toggle) => branchButton(toggle),
                      builder: (context, levels) => SizedBox(
                        width: 22 * 14 * desktopPx - 10,
                        child: BranchMenu(
                          menus: _menusOf(GitItemLook.menu),
                          levels: levels,
                          status: status,
                          sheet: false,
                        ),
                      ),
                    ),
            ),
          ),
          SizedBox(width: 2 * k),
          DropMenu(
            handle: _fetchMenu,
            contextMenu: true,
            dropdown: true,
            place: _below,
            rootForm: _popForm,
            back: pop?.title,
            builder: popBody,
            anchor: (open, toggle) => _Tool(
              icon: TapIcon.cloudDownload,
              label: '获取',
              labels: labels,
              busy: busy == 'fetch',
              onTap: busy != null ? null : () => _runBar(const GitTask(GitDoing.fetch, 'fetch'), _fetchMenu),
            ),
          ),
          SizedBox(width: 2 * k),
          DropMenu(
            handle: _pullMenu,
            contextMenu: true,
            dropdown: true,
            place: _below,
            rootForm: _popForm,
            back: pop?.title,
            builder: popBody,
            anchor: (open, toggle) => _Tool(
              icon: TapIcon.arrowDownToLine,
              label: '拉取',
              labels: labels,
              busy: busy == 'pull',
              onTap: busy != null || detached ? null : () => _runBar(const GitTask(GitDoing.pull, 'pull'), _pullMenu),
            ),
          ),
          SizedBox(width: 2 * k),
          // 推送：先在按鈕下面看要推送的提交（一打開就在「推送」那一層）。
          DropMenu(
            contextMenu: true,
            dropdown: true,
            place: _below,
            rootForm: true,
            back: '推送',
            builder: (context, levels) => _startLevel(
              context,
              '推送',
              ListenableBuilder(
                listenable: _runner,
                builder: (context, _) => AbsorbPointer(absorbing: _runner.busy != null, child: _menus.pushBody(levels)),
              ),
              form: true,
            ),
            anchor: (open, toggle) => _Tool(
              icon: TapIcon.arrowUpFromLine,
              label: '推送',
              labels: labels,
              busy: busy == 'push' || busy == 'forcePush',
              onTap: busy != null || detached ? null : toggle,
            ),
          ),
          SizedBox(width: 2 * k),
          // 網頁端：按鈕右下角往左 4、往下 4，照右鍵選單畫（ActionMenu）。
          DropMenu(
            contextMenu: true,
            anchor: (open, toggle) => TouchHitPad(
              enabled: UiScale.touchOf(context),
              minWidth: 36,
              minHeight: 36,
              child: InspIconButton(icon: TapIcon.ellipsis, label: '更多 Git 操作', small: true, size: 16, onTap: toggle),
            ),
            builder: (context, levels) => _menuColumn([
              GitMenuItem(
                icon: TapIcon.archive,
                label: '贮藏更改…',
                chevron: true,
                onTap: () => levels.push(_menus.stashForm),
              ),
              GitMenuItem(
                icon: TapIcon.archiveRestore,
                label: '取消贮藏…',
                chevron: true,
                onTap: () => levels.push(_menus.unstash),
              ),
              if (operation != null)
                GitMenuItem(
                  icon: TapIcon.circleStop,
                  label: '中止合并或变基…',
                  separated: true,
                  onTap: () => _menus.confirm(
                    levels,
                    const GitTask(GitDoing.abort, 'abort'),
                    text: '中止正在进行的合并、变基或拣选？将恢复到开始之前的状态，已解决的冲突也会丢弃。',
                    action: '中止',
                  ),
                ),
              GitMenuItem(
                icon: TapIcon.refreshCw,
                label: '刷新',
                separated: true,
                onTap: () => levels.choose(() {
                  widget.git?.refresh();
                  _load();
                }),
              ),
            ]),
          ),
        ],
      ),
    );
  }

  /// 第二列（`.git-filter`）：看哪些分支的提交，右邊是搜尋；搜尋時整列是輸入框。
  Widget _filter(InspectorView view) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final focused = _searchFocus.hasFocus;
    return Container(
      constraints: BoxConstraints(minHeight: 36 * k),
      padding: EdgeInsets.fromLTRB(10 * k, 0, 8 * k, 6 * k),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: c.border, width: 1 * k),
        ),
      ),
      child: _searching
          ? Semantics(
              label: '搜索提交',
              textField: true,
              child: AnimatedContainer(
                duration: TapMotion.fast,
                height: 30 * 13 / 14,
                padding: EdgeInsets.fromLTRB(9 * k, 0, 2 * k, 0),
                decoration: BoxDecoration(
                  color: c.bg,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * k),
                  border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border, width: 1 * k),
                  boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * k)],
                ),
                child: Row(
                  children: [
                    TapIconView(TapIcon.search, size: 14 * k, color: c.mutedFg),
                    SizedBox(width: 7 * k),
                    Expanded(
                      child: CallbackShortcuts(
                        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _clearSearch},
                        child: CupertinoTextField(
                          cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                          controller: _draft,
                          focusNode: _searchFocus,
                          autofocus: true,
                          decoration: null,
                          padding: EdgeInsets.zero,
                          style: TapText.sans(13, height: 19.5, color: c.fg),
                          placeholder: '搜索说明、作者、hash',
                          placeholderStyle: TapText.sans(13, height: 19.5, color: c.mutedFg),
                          cursorColor: c.brand,
                          autocorrect: false,
                          enableSuggestions: platformEnableSuggestions(),
                          textCapitalization: TextCapitalization.none,
                          textInputAction: TextInputAction.search,
                          onChanged: _typed,
                        ),
                      ),
                    ),
                    TouchHitPad(
                      enabled: UiScale.touchOf(context),
                      minWidth: 36,
                      minHeight: 36,
                      child: InspIconButton(icon: TapIcon.x, label: '清除搜索', small: true, size: 14, onTap: _clearSearch),
                    ),
                  ],
                ),
              ),
            )
          : Row(
              children: [
                GitSegment<LogScope>(
                  label: '看哪些分支的提交',
                  items: _scopes,
                  value: view.logScope,
                  onChanged: (scope) => widget.onView((view) => view.patch(logScope: scope)),
                ),
                const Spacer(),
                TouchHitPad(
                  enabled: UiScale.touchOf(context),
                  minWidth: 36,
                  minHeight: 36,
                  child: InspIconButton(
                    icon: TapIcon.search,
                    label: '搜索提交',
                    small: true,
                    onTap: () => setState(() => _searching = true),
                  ),
                ),
              ],
            ),
    );
  }

  /// 一個提交（`.git-detail`）：完整說明、作者、時間、hash、父提交，改了哪些檔案；點檔案看 diff。
  Widget _commitDetail(GitStatus? status, InspectorView view) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final detail = _detail;
    final sheet = widget.sheet;
    final bottom = sheet ? MediaQuery.viewPaddingOf(context).bottom : 0.0;
    final now = clock.now().millisecondsSinceEpoch;
    // 提交的動作：電腦在上方那條的右邊；手機面板的標題列已經寫著 hash，「⋯」放在說明旁邊。
    // 網頁端：按鈕右下角往左 4、往下 4（`rect.right - 4, rect.bottom + 4`），照右鍵選單畫。
    final actions = DropMenu(
      contextMenu: true,
      anchor: (open, toggle) => TouchHitPad(
        enabled: UiScale.touchOf(context),
        minWidth: 36,
        minHeight: 36,
        child: InspIconButton(
          icon: TapIcon.ellipsis,
          label: '提交的操作',
          small: !sheet,
          size: 16,
          onTap: detail == null ? null : toggle,
        ),
      ),
      builder: (context, levels) => _menuColumn(
        detail == null ? const [] : _commitActions(levels, status, (hash: detail.hash, subject: detail.subject)),
      ),
    );
    final label = TapText.sans(11.1429, height: 17.4107, color: c.mutedFg);
    final value = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    Widget meta(String name, Widget child) => Padding(
      padding: EdgeInsets.only(bottom: 6 * k),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 4.6 * 11.1429,
            child: Text(name, style: label),
          ),
          SizedBox(width: 8 * k),
          Expanded(child: child),
        ],
      ),
    );
    final sum = detail == null ? (added: 0, removed: 0) : totals(detail.files);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!sheet)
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
                InspIconButton(
                  icon: TapIcon.arrowLeft,
                  label: '回到提交图',
                  small: true,
                  size: 16,
                  onTap: () => widget.onView((view) => view.patch(commit: null, commitFile: null)),
                ),
                SizedBox(width: 8 * k),
                Text(
                  shortHash(view.commit!),
                  style: TapText.mono(12.0714, height: 18.1, weight: FontWeight.w600, color: c.fg),
                ),
                if (detail != null && detail.hash == status?.head) ...[SizedBox(width: 8 * k), const _HeadTag()],
                const Spacer(),
                actions,
              ],
            ),
          ),
        Expanded(
          child: _detailError != null
              ? Padding(
                  padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: GitErrorView(error: _detailError!, doing: GitDoing.fetch),
                  ),
                )
              : detail == null
              ? const EmptyNote('正在读取提交…')
              : SelectionArea(
                  focusNode: _detailSelectionFocus,
                  child: ListView(
                    padding: EdgeInsets.fromLTRB(14 * k, 12 * k, 14 * k, bottom > 16 ? bottom : 16 * k),
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Text(
                              detail.subject.isEmpty ? '（没有说明）' : detail.subject,
                              style: TapText.sans(13.9286, height: 20.1964, weight: FontWeight.w600, color: c.fg),
                            ),
                          ),
                          // `.git-detail-head > .git-more`：往上 6、往右 8（`margin: -6px -8px 0 auto`），上外距是負的，標題那一列
                          // 只算它扣掉 6 的高（25.6），下面的標籤跟著貼近。
                          if (sheet) ...[
                            SizedBox(width: 4 * k),
                            SelectionContainer.disabled(
                              child: PullUp(
                                by: 6 * k,
                                child: Transform.translate(offset: Offset(8 * k, 0), child: actions),
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (detail.body.isNotEmpty) ...[
                        SizedBox(height: 8 * k),
                        Text(detail.body, style: TapText.sans(12.0714, height: 19.3143, color: c.fg2)),
                      ],
                      if (detail.refs.isNotEmpty) ...[
                        SizedBox(height: 10 * k),
                        SelectionContainer.disabled(
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: _RefPills(refs: detail.refs),
                          ),
                        ),
                      ],
                      Container(
                        margin: EdgeInsets.only(top: 14 * k),
                        padding: EdgeInsets.only(top: 12 * k),
                        decoration: BoxDecoration(
                          border: Border(
                            top: BorderSide(color: c.border, width: 1 * k),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            meta(
                              '作者',
                              Text.rich(
                                TextSpan(
                                  children: [
                                    TextSpan(text: '${detail.author} '),
                                    TextSpan(
                                      text: detail.email,
                                      style: TextStyle(color: c.mutedFg),
                                    ),
                                  ],
                                ),
                                style: value,
                              ),
                            ),
                            meta(
                              '时间',
                              Text.rich(
                                TextSpan(
                                  children: [
                                    TextSpan(text: commitDate(detail.at * 1000)),
                                    if (now - detail.at * 1000 < 7 * 86400000)
                                      TextSpan(
                                        text: ' · ${relativeTime(detail.at * 1000, now)}前',
                                        style: TextStyle(color: c.mutedFg),
                                      ),
                                  ],
                                ),
                                style: value,
                              ),
                            ),
                            if (detail.committer.isNotEmpty && detail.committer != detail.author)
                              meta('提交者', Text(detail.committer, style: value)),
                            meta(
                              '哈希',
                              FocusTap(
                                onTap: () => _copyHash(detail.hash),
                                unit: k,
                                child: Semantics(
                                  container: true,
                                  button: true,
                                  label: _copied ? '已复制' : '复制 ${detail.hash}',
                                  onTap: () => _copyHash(detail.hash),
                                  excludeSemantics: true,
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () => _copyHash(detail.hash),
                                    child: Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            detail.hash,
                                            style: TapText.mono(10.6786, height: 17.4107, color: c.fg2),
                                          ),
                                        ),
                                        SizedBox(width: 6 * k),
                                        SelectionContainer.disabled(
                                          child: TapIconView(
                                            _copied ? TapIcon.check : TapIcon.copy,
                                            size: 13 * k,
                                            stroke: _copied ? 2 : 1.75,
                                            color: c.mutedFg,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            if (detail.parents.isNotEmpty)
                              meta(
                                detail.parents.length > 1 ? '父提交（合并）' : '父提交',
                                SelectionContainer.disabled(
                                  child: Transform.translate(
                                    offset: Offset(-8 * k, 0),
                                    child: Wrap(
                                      spacing: 4 * k,
                                      children: [
                                        for (final parent in detail.parents)
                                          _ParentLink(
                                            hash: parent,
                                            onTap: () =>
                                                widget.onView((view) => view.patch(commit: parent, commitFile: null)),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      SelectionContainer.disabled(
                        child: Container(
                          margin: EdgeInsets.only(top: 10 * k, bottom: 4 * k),
                          padding: EdgeInsets.only(top: 12 * k),
                          decoration: BoxDecoration(
                            border: Border(
                              top: BorderSide(color: c.border, width: 1 * k),
                            ),
                          ),
                          child: Row(
                            children: [
                              Text('${detail.files.length}${detail.truncated ? '+' : ''} 个文件', style: label),
                              SizedBox(width: 10 * k),
                              ChangeStat(added: sum.added, removed: sum.removed),
                              if (detail.parents.length > 1) ...[
                                SizedBox(width: 10 * k),
                                Text('相对第一个父提交', style: label),
                              ],
                            ],
                          ),
                        ),
                      ),
                      for (final file in detail.files)
                        SelectionContainer.disabled(
                          child: _Pressable(
                            label: file.path,
                            onTap: () => widget.onView((view) => view.patch(commitFile: file.path)),
                            child: Container(
                              constraints: BoxConstraints(minHeight: 36 * k),
                              padding: EdgeInsets.symmetric(vertical: 5 * k),
                              child: Row(
                                children: [
                                  ChangeKindMark(file.kind),
                                  SizedBox(width: 10 * k),
                                  Expanded(child: FileLabel(path: file.path)),
                                  SizedBox(width: 10 * k),
                                  if (file.binary)
                                    Text('二进制', style: TapText.sans(10.6786, height: 16, color: c.mutedFg))
                                  else
                                    ChangeStat(added: file.added, removed: file.removed),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  Future<void> _copyHash(String hash) async {
    await Clipboard.setData(ClipboardData(text: hash));
    if (!mounted) return;
    setState(() => _copied = true);
    Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  /// 提交裡一個檔案的 diff：上面一列是檔名與目錄（手機只寫目錄，檔名在面板標題列）、增刪行數、上/下翻檔、折行切換、（電腦）左右對照。
  Widget _fileDiff(InspectorView view) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final sheet = widget.sheet;
    final bottom = sheet ? MediaQuery.viewPaddingOf(context).bottom : 0.0;
    final diff = _diff;
    final path = view.commitFile!;
    final parts = splitPath(path);
    final commitFiles = _detail?.files ?? const <GitFile>[];
    final fileIndex = commitFiles.indexWhere((entry) => entry.path == path);
    final file = fileIndex >= 0 ? commitFiles[fileIndex] : null;
    final prevPath = fileIndex > 0 ? commitFiles[fileIndex - 1].path : null;
    final nextPath = fileIndex >= 0 && fileIndex < commitFiles.length - 1 ? commitFiles[fileIndex + 1].path : null;
    return LayoutBuilder(
      builder: (context, box) {
        final narrow = box.maxWidth / k < splitMinWidth;
        final parsed = diff == null ? null : parseUnifiedDiff(diff.text);
        Widget body;
        if (_diffError != null) {
          body = EmptyNote('读不到 diff：$_diffError');
        } else if (diff == null || parsed == null) {
          body = const EmptyNote('正在读取 diff…');
        } else {
          body = parsed.binary || (file?.binary ?? false)
              ? const EmptyNote('二进制文件，没有文字 diff。')
              : parsed.hunks.isEmpty
              ? const EmptyNote('没有文字改动（可能只改了权限或改了名）。')
              : Padding(
                  padding: EdgeInsets.only(top: 8 * k),
                  child: DiffView(
                    hunks: parsed.hunks,
                    truncated: diff.truncated,
                    split: widget.split && !narrow,
                    wrap: _diffWrap,
                  ),
                );
        }
        final gap = (sheet ? 4 : 6) * k;
        return Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (node, event) {
            if (event is! KeyDownEvent || commitFiles.length <= 1) return KeyEventResult.ignored;
            if (FocusManager.instance.primaryFocus?.context?.widget is EditableText) return KeyEventResult.ignored;
            if (HardwareKeyboard.instance.isMetaPressed ||
                HardwareKeyboard.instance.isControlPressed ||
                HardwareKeyboard.instance.isAltPressed) {
              return KeyEventResult.ignored;
            }
            if (event.logicalKey == LogicalKeyboardKey.bracketLeft && prevPath != null) {
              widget.onView((v) => v.patch(commitFile: prevPath));
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.bracketRight && nextPath != null) {
              widget.onView((v) => v.patch(commitFile: nextPath));
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                constraints: BoxConstraints(minHeight: 44 * k),
                padding: EdgeInsets.fromLTRB((sheet ? 12 : 10) * k, 0, 8 * k, 0),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(color: c.border, width: 1 * k),
                  ),
                ),
                child: Row(
                  children: [
                    if (!sheet) ...[
                      InspIconButton(
                        icon: TapIcon.arrowLeft,
                        label: '回到这个提交',
                        small: true,
                        size: 16,
                        onTap: () => widget.onView((view) => view.patch(commitFile: null)),
                      ),
                      SizedBox(width: 8 * k),
                    ],
                    Expanded(
                      child: sheet
                          ? Text(
                              parts.dir.isEmpty ? '根目录' : parts.dir,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.mono(10.2143, height: 11, color: c.mutedFg),
                            )
                          : FileLabel(path: parts.dir.isEmpty ? '根目录/${parts.name}' : path),
                    ),
                    if (file != null) ...[SizedBox(width: gap), ChangeStat(added: file.added, removed: file.removed)],
                    if (commitFiles.length > 1 && fileIndex >= 0) ...[
                      SizedBox(width: gap),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TouchHitPad(
                            enabled: touch,
                            minWidth: 36,
                            minHeight: 36,
                            child: InspIconButton(
                              icon: TapIcon.chevronLeft,
                              label: '上一个文件',
                              small: true,
                              size: 14,
                              width: sheet ? 24 : null,
                              height: sheet ? 24 : null,
                              onTap: prevPath == null
                                  ? null
                                  : () => widget.onView((v) => v.patch(commitFile: prevPath)),
                            ),
                          ),
                          Padding(
                            padding: EdgeInsets.symmetric(horizontal: 2 * k),
                            child: Text(
                              '${fileIndex + 1}/${commitFiles.length}',
                              style: TapText.sans(
                                10.6786,
                                height: 16,
                                color: c.mutedFg,
                              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                            ),
                          ),
                          TouchHitPad(
                            enabled: touch,
                            minWidth: 36,
                            minHeight: 36,
                            child: InspIconButton(
                              icon: TapIcon.chevronRight,
                              label: '下一个文件',
                              small: true,
                              size: 14,
                              width: sheet ? 24 : null,
                              height: sheet ? 24 : null,
                              onTap: nextPath == null
                                  ? null
                                  : () => widget.onView((v) => v.patch(commitFile: nextPath)),
                            ),
                          ),
                        ],
                      ),
                    ],
                    SizedBox(width: gap),
                    TouchHitPad(
                      enabled: touch,
                      minWidth: 36,
                      minHeight: 36,
                      child: InspIconButton(
                        icon: _diffWrap ? TapIcon.arrowLeftRight : TapIcon.cornerDownLeft,
                        label: _diffWrap ? '切换为横向滚动' : '切换为自动折行',
                        small: true,
                        size: 14,
                        on: !_diffWrap,
                        onTap: () => setState(() => _diffWrap = !_diffWrap),
                      ),
                    ),
                    if (!sheet && widget.onSplit != null) ...[
                      SizedBox(width: gap),
                      SplitToggle(
                        split: widget.split,
                        narrow: narrow,
                        onSplit: widget.onSplit!,
                        onExpand: parsed == null || parsed.hunks.isEmpty
                            ? null
                            : () {
                                final size = MediaQuery.sizeOf(context);
                                showSheet<void>(
                                  context,
                                  title: path,
                                  wide: true,
                                  width: math.min(1180.0, size.width / k - 32),
                                  height: size.height / k - 48,
                                  builder: (context) => SingleChildScrollView(
                                    padding: EdgeInsets.all(14 * cssPx(context)),
                                    child: DiffView(hunks: parsed.hunks, truncated: diff!.truncated, split: true),
                                  ),
                                );
                              },
                      ),
                    ],
                  ],
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(8 * k, 0, 8 * k, bottom > 16 ? bottom : 16 * k),
                  child: body,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 「HEAD」的小標（`.git-tag`）。
class _HeadTag extends StatelessWidget {
  const _HeadTag();

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Container(
      height: 18,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      alignment: Alignment.center,
      decoration: BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      child: Text('HEAD', style: TapText.sans(10.2143, height: 14, color: c.brand)),
    );
  }
}

/// 父提交的短 hash（`.git-parents .text-button`）：點了看那個提交。
class _ParentLink extends StatelessWidget {
  const _ParentLink({required this.hash, required this.onTap});

  final String hash;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) =>
      TapTextButton(label: shortHash(hash), size: 11.1429, height: 24, onPressed: onTap);
}

/// 提交圖的一列（`.git-commit`）：左邊是線道，右邊是分支與標籤的小膠囊、說明（HEAD 的加粗）；手機上第二行是作者與時間，
/// 電腦上作者（欄夠寬時）與時間在右邊。長按、右鍵開動作。
class _CommitRow extends StatelessWidget {
  const _CommitRow({
    super.key,
    required this.commit,
    required this.row,
    required this.lanes,
    required this.sizes,
    required this.head,
    required this.sheet,
    required this.author,
    required this.onOpen,
    required this.onMenu,
  });

  final LogCommit commit;
  final GraphRow? row;
  final int lanes;
  final _Sizes sizes;
  final bool head;
  final bool sheet;

  /// 電腦上欄夠寬（超過 440）才寫作者。
  final bool author;
  final VoidCallback onOpen;
  final ValueChanged<Offset> onMenu;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final when = relativeTime(commit.at * 1000, clock.now().millisecondsSinceEpoch);
    final subject = commit.subject.isEmpty ? '（没有说明）' : commit.subject;
    final size = sheet ? 12.5357 : 11.6071;
    final small = TapText.sans(10.6786, height: 16, color: c.mutedFg);
    return _Pressable(
      label: '$subject，${shortHash(commit.hash)} · ${commit.author} · $when',
      onTap: onOpen,
      // 選單在這一列的左下（左邊往右 24、底邊往上 2）；右鍵在游標處。
      onHold: (rect) => onMenu(Offset(rect.left + 24, rect.bottom - 2)),
      onSecondary: onMenu,
      child: Padding(
        padding: EdgeInsets.fromLTRB(2 * k, 0, (sheet ? 10 : 8) * k, 0),
        child: Row(
          children: [
            SizedBox(
              width: lanes * sizes.lane * k,
              height: sizes.row * k,
              child: CustomPaint(
                painter: _GraphPainter(
                  row: row,
                  lanes: lanes,
                  lane: sizes.lane * k,
                  head: head,
                  colorOf: (color) => _laneColor(context, color),
                  scale: k,
                ),
              ),
            ),
            SizedBox(width: (sheet ? 8 : 6) * k),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  LayoutBuilder(
                    builder: (context, line) => Row(
                      children: [
                        if (commit.refs.isNotEmpty) ...[
                          // 小膠囊最多佔這一行的六成（`.git-refs` 的 max-width: 60%）。
                          ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: line.maxWidth * 0.6),
                            child: _RefPills(refs: commit.refs, limit: sheet ? 2 : 3),
                          ),
                          SizedBox(width: 5 * k),
                        ],
                        Expanded(
                          child: Text(
                            subject,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(
                              size,
                              height: size * 1.5,
                              weight: head ? FontWeight.w600 : FontWeight.w400,
                              color: head ? c.fg : c.fg2,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (sheet) ...[
                    SizedBox(height: 2 * k),
                    Text('${commit.author} · $when', maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
                  ],
                ],
              ),
            ),
            if (!sheet && author) ...[
              SizedBox(width: 6 * k),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: 6.5 * 14 * k),
                child: Text(commit.author, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
              ),
            ],
            if (!sheet) ...[
              SizedBox(width: 6 * k),
              ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 3.2 * 10.6786),
                child: Text(
                  when,
                  textAlign: TextAlign.right,
                  style: small.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 一列的線道（GraphCell）：上半段、下半段的線與節點；超過能畫的欄數時擠在最後一欄。
class _GraphPainter extends CustomPainter {
  _GraphPainter({
    required this.row,
    required this.lanes,
    required this.lane,
    required this.head,
    required this.colorOf,
    required this.scale,
  });

  final GraphRow? row;
  final int lanes;
  final double lane;
  final bool head;

  final Color Function(int color) colorOf;
  final double scale;

  double _x(int at) => (at < lanes - 1 ? at : lanes - 1) * lane + lane / 2;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    final middle = size.height / 2;
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6 * scale
      ..strokeCap = StrokeCap.round;
    void edge(Edge edge, double y1, double y2) {
      final x1 = _x(edge.from);
      final x2 = _x(edge.to);
      final path = Path()..moveTo(x1, y1);
      if (x1 == x2) {
        path.lineTo(x1, y2);
      } else {
        final bend = (y1 + y2) / 2;
        path.cubicTo(x1, bend, x2, bend, x2, y2);
      }
      canvas.drawPath(path, line..color = colorOf(edge.color));
    }

    final row = this.row;
    if (row != null) {
      for (final item in row.up) {
        edge(item, 0, middle);
      }
      for (final item in row.down) {
        edge(item, middle, size.height);
      }
    }
    // 節點：網頁端的圓有一圈同色的框線（`.lane-N` 的 stroke 蓋過 `.node` 的底色），看起來比半徑大半個線寬。
    final radius = head ? 4.5 + 1 : 3.5 + 0.8;
    canvas.drawCircle(Offset(_x(row?.lane ?? 0), middle), radius * scale, Paint()..color = colorOf(row?.color ?? 0));
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GraphPainter old) =>
      !identical(old.row, row) || old.lanes != lanes || old.lane != lane || old.head != head;
}

/// 分支與標籤的小膠囊（`.git-ref`）：目前的分支實心、本地描邊、遠端淡色、標籤帶圖示；跟遠端同步的本地分支帶雲。
class _RefPills extends StatelessWidget {
  const _RefPills({required this.refs, this.limit});

  final List<RefLabel> refs;
  final int? limit;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final pills = compactRefs(refs);
    final shown = limit == null ? pills : pills.take(limit!).toList();
    Widget pill(RefLabel ref) {
      final strong = ref.current || ref.kind == 'head';
      final color = strong
          ? c.brandFg
          : ref.kind == 'remote'
          ? c.mutedFg
          : c.brand;
      return Container(
        height: 17 * 13 / 14,
        constraints: BoxConstraints(maxWidth: 9 * 14 * k),
        padding: EdgeInsets.symmetric(horizontal: 6 * k),
        decoration: BoxDecoration(
          color: strong ? c.brandFill : null,
          border: Border.all(
            color: strong
                ? const Color(0x00000000)
                : ref.kind == 'remote'
                ? c.border
                : mix(c.brand, 0.45, const Color(0x00000000)),
            width: 1 * k,
          ),
          borderRadius: BorderRadius.circular(TapSizes.radiusPill),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (ref.kind == 'tag') ...[
              TapIconView(TapIcon.tag, size: 10 * k, stroke: 2, color: color),
              SizedBox(width: 2 * k),
            ],
            Flexible(
              child: Text(
                ref.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.mono(9.75, height: 9.75, weight: FontWeight.w500, color: color),
              ),
            ),
            if (ref.synced != null) ...[
              SizedBox(width: 2 * k),
              TapIconView(TapIcon.cloud, size: 10 * k, stroke: 2, color: color),
            ],
          ],
        ),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (index, ref) in shown.indexed) ...[
          if (index > 0) SizedBox(width: 3 * k),
          Flexible(child: pill(ref)),
        ],
        if (shown.length < pills.length) ...[
          SizedBox(width: 3 * k),
          Container(
            height: 17 * 13 / 14,
            padding: EdgeInsets.symmetric(horizontal: 6 * k),
            alignment: Alignment.center,
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
            child: Text(
              '+${pills.length - shown.length}',
              style: TapText.mono(9.75, height: 9.75, weight: FontWeight.w500, color: c.mutedFg),
            ),
          ),
        ],
      ],
    );
  }
}

/// 工具列的一顆（`.git-tool`）：圖示與字（欄窄時只留圖示），28×縮放高。
class _Tool extends StatelessWidget {
  const _Tool({required this.icon, required this.label, required this.labels, required this.onTap, this.busy = false});

  final TapIcon icon;
  final String label;
  final bool labels;
  final bool busy;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return TouchHitPad(
      enabled: UiScale.touchOf(context),
      minWidth: 36,
      minHeight: 36,
      child: Opacity(
        opacity: onTap == null && !busy ? 0.45 : 1,
        child: _Pressable(
          label: label,
          onTap: onTap,
          child: Container(
            height: 28 * 13 / 14,
            padding: EdgeInsets.symmetric(horizontal: 7 * k),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (busy)
                  Spinner(size: 15 * k, color: c.mutedFg)
                else
                  TapIconView(icon, size: 15 * k, color: c.mutedFg),
                if (labels) ...[
                  SizedBox(width: 4 * k),
                  Text(label, style: TapText.sans(11.6071, height: 17.4, color: c.fg2)),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 按著（與滑鼠移上去）時淡灰底的一塊。
class _Pressable extends StatefulWidget {
  const _Pressable({required this.child, required this.onTap, required this.label, this.onHold, this.onSecondary});

  /// 長按（交出這一塊在畫面上的位置）、右鍵（游標的位置）。
  final ValueChanged<Rect>? onHold;
  final ValueChanged<Offset>? onSecondary;
  final Widget child;
  final VoidCallback? onTap;
  final String label;

  @override
  State<_Pressable> createState() => _PressableState();
}

class _PressableState extends State<_Pressable> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lit = widget.onTap != null && (_down || (_over && !UiScale.touchOf(context)));
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusXs * 6 / 5 * k,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: widget.onTap != null,
        label: widget.label,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: BrowserContextMenuGuard(
            enabled: widget.onSecondary != null,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: widget.onTap == null ? null : (_) => setState(() => _down = true),
              onTapCancel: () => setState(() => _down = false),
              onTapUp: (_) => setState(() => _down = false),
              onTap: widget.onTap,
              onLongPress: widget.onHold == null
                  ? null
                  : () {
                      final box = context.findRenderObject();
                      if (box is RenderBox) widget.onHold!(box.localToGlobal(Offset.zero) & box.size);
                    },
              onSecondaryTapUp: widget.onSecondary == null
                  ? null
                  : (details) => widget.onSecondary!(details.globalPosition),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: lit ? c.muted : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * k),
                ),
                child: widget.child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
