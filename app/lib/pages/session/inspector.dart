// 右側欄的外框（參考 Cursor、Claude Code 桌面版、Codex 的右欄）。對應 web/src/Inspector.tsx、App.tsx 的右側欄版面與
// inspector.css 的 .insp、.insp-head、.insp-sheet、.inspector：
// - 頂上一排圖示分頁「详情｜交付｜改动｜文件｜Git｜终端｜子代理」（icon_tabs.dart），看著的那個寫出名稱；改动、文件、终端、
//   子代理的角標寫著幾個。不自動切換分頁；每個會話記著上次看的分頁與範圍（logic/inspector.dart 的 inspectorViewOf，
//   記在記憶體裡，第一次是详情；終端會話沒有详情，是改动）。
// - 手機：從右側推入、佔滿畫面的一頁（Sheet 的 right）：上面一列是分頁與關閉鍵；看 diff、預覽這類第二層時換成返回、
//   檔名與關閉鍵。整頁往右滑收起（ui/swipe_lock.dart 的 PanelSwipeBack：判定為橫向之後裡面的捲動區不再上下捲）；從螢幕
//   右緣往左拉也能拉出來（session_screen.dart）。
// - 電腦：固定在會話區右邊的一張卡片（四周留 8 露出底色、圓角 12、細框、淡陰影），頂上一列是分頁；左緣拖動調整寬度
//   （260–520，記在這台裝置），看 diff、預覽時暫時放寬；對話區留不下 560 時浮在對話上面（點外面或 Esc 收起）。開關是頂欄
//   右邊那一顆（topbar.dart），開著沒有記在這台裝置。
import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/models.dart';
import '../../cli/agy_auto_mode.dart' show AgyAutoStatus;
import '../../cli/session.dart' show OptionOverride;
import '../../logic/worktree.dart' show sessionWorkPath;
import '../../logic/agent_kinds.dart';
import '../../logic/files.dart' show sessionFiles;
import '../../logic/git.dart';
import '../../logic/inspector.dart';
import '../../logic/inspector_layout.dart';
import '../../logic/limits.dart' show pacesOf;
import '../../platform/open_url.dart';
import '../../platform/window_chrome.dart';
import '../../state/git_feed.dart';
import '../../state/prefs.dart';
import '../../state/transcript_feed.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart' show TouchHitPad;
import '../../ui/float_portal.dart' show RouteBackScope;
import '../../ui/icon.dart';
import '../../ui/markdown.dart' show parsePreviewTarget;
import '../../ui/panel_motion.dart';
import '../../ui/resize_handle.dart';
import '../../ui/swipe_lock.dart';
import '../../ui/theme_part.dart';
import '../../ui/theme_surface.dart';
import '../../ui/ui_scale.dart';
import '../../ui/web_frame.dart' show FrameStill;
import 'changes_panel.dart';
import 'details_panel.dart';
import 'files_panel.dart';
import 'git_panel.dart';
import 'icon_tabs.dart';
import 'pull_request.dart' show PullLoader;
import 'result_panel.dart';
import 'shells_panel.dart';
import 'subagents_panel.dart';
import 'inspector_parts.dart';

/// 右側欄要的資料與動作（會話畫面給）。
class InspectorData {
  const InspectorData({
    required this.space,
    required this.session,
    required this.onMissing,
    this.project,
    this.feed,
    this.available = false,
    this.git,
    this.working = false,
    this.prefs,
    this.result = const ResultActions(),
    this.onReference,
    this.onComments,
    this.onFillComposer,
    this.readOnly = false,
    this.onJump,
    this.onManage,
    this.onAnnotateFile,
    this.shellDocked = false,
    this.overrides = const OptionOverride(),
    this.agyAutoStatus,
    this.sessionContextWindow,
    this.models,
    this.team,
    this.fileInitialLine,
    this.fileEndLine,
    this.gitNotice,
  });

  /// 將提示詞片段（如 CI 失敗日誌修復指令）填入會話輸入框但不自動送出。
  final ValueChanged<String>? onFillComposer;

  /// 輸入權在其他裝置時鎖定寫入類動作。
  final bool readOnly;

  /// 「Git」頂端的提示（工作目錄在共享副本裡、來源有新版本時的「更新」，見 pool_sync_panel.dart 的 PoolUpdateNote）。
  final Widget? gitNotice;

  /// 預覽「文件」分頁目標檔案時的起始行（1-based）；可選。
  final int? fileInitialLine;

  /// 預覽「文件」分頁目標檔案時的結束行（1-based，包含）；可選。
  final int? fileEndLine;

  /// Antigravity Auto 模式最近一次向後端查得的可用性與實際模式（「详情」與模式膠囊採同一套規則）。
  final AgyAutoStatus? agyAutoStatus;

  /// 團隊模式的統籌會話：「团队」分頁的內容（任务、成员、验证、分支改动，pages/team/team_inspector.dart），
  /// 排第一；不是時是 null，沒有這個分頁。
  final Widget Function(BuildContext context, VoidCallback onClose)? team;

  /// 單會話覆蓋的上下文上限。
  final int? sessionContextWindow;

  /// 該 CLI 的模型目錄。
  final AgentModels? models;

  /// 電腦上會話底下開的終端放在對話下面（設定的「开的终端」）：右側欄就不再有「终端」分頁（手機的一頁照舊有）。
  final bool shellDocked;

  /// 輸入卡上剛改、CLI 還沒回報的設定（「详情」的模型、思考强度、审批模式先照它寫）。
  final OptionOverride overrides;

  /// 跳到對話裡的那一輪（「详情」的長條圖、讀出列的「定位」）。
  final ValueChanged<String>? onJump;

  /// 打開「管理会话」的某一頁（「详情」的「配置」「权限与设置」）。
  final ValueChanged<String>? onManage;

  /// 「文件」裡網頁的「标注」（見 file_annotator.dart）；會話結束了沒有輸入卡，不給。
  final ValueChanged<String>? onAnnotateFile;

  /// 「改动」的「只引用行号」：把「檔案:L行號」放進輸入卡。
  final ValueChanged<String>? onReference;

  /// 「改动」裡攢著的評論整理成的一段話放進輸入卡；放不進去時傳回 false。會話結束了（沒有輸入卡）是 null。
  final bool Function(String text)? onComments;

  final ServerSpace space;
  final Session session;
  final Project? project;

  /// 對話紀錄（有對話視圖的 CLI 才有）。
  final TranscriptSource? feed;

  /// 已對上 CLI 的紀錄檔（「这段对话」「上一轮」與「本会话」都靠它）。
  final bool available;

  /// 工作目錄的 git 狀態（看得到這個會話時才有）。
  final GitFeed? git;

  /// CLI 正在工作（最後一輪還在進行）。
  final bool working;
  final Prefs? prefs;
  final ValueChanged<String> onMissing;

  /// 交付卡上的動作（目標、驗收、預覽、帶上失敗的測試繼續）。
  final ResultActions result;
}

/// 詳情排第一，接著照做事的順序：交付、改了什麼、檔案與 Git，其餘放後面。
const _tabs = [
  InspectorTab.details,
  InspectorTab.result,
  InspectorTab.changes,
  InspectorTab.files,
  InspectorTab.git,
  InspectorTab.terminal,
  InspectorTab.agents,
];

/// 沒有用量資料的會話（終端）沒有「详情」；它本身就是終端，也不需要「终端」。
const _plainTabs = [InspectorTab.changes, InspectorTab.files, InspectorTab.git];

const tabLabel = {
  InspectorTab.team: '团队',
  InspectorTab.details: '详情',
  InspectorTab.result: '交付',
  InspectorTab.agents: '子代理',
  InspectorTab.changes: '改动',
  InspectorTab.files: '文件',
  InspectorTab.git: 'Git',
  InspectorTab.terminal: '终端',
};

const _tabIcon = {
  InspectorTab.team: TapIcon.messagesSquare,
  InspectorTab.details: TapIcon.info,
  InspectorTab.result: TapIcon.clipboardCheck,
  InspectorTab.agents: TapIcon.bot,
  InspectorTab.changes: TapIcon.fileDiff,
  InspectorTab.files: TapIcon.folder,
  InspectorTab.git: TapIcon.gitBranch,
  InspectorTab.terminal: TapIcon.squareTerminal,
};

/// 這個會話的右側欄有哪幾個分頁、現在看哪一個（網頁端 Inspector 的 tabList 與 tab）。
({List<InspectorTab> tabs, InspectorTab tab}) inspectorTabs(
  InspectorData data,
  InspectorView view, {
  bool sheet = false,
}) {
  final metered = hasTranscript(data.session.agent);
  // 照狀態列同一份：讀不到時有上一次的就沿用，沒有時跟不是倉庫一樣不放 Git 分頁。
  final status = data.git?.known;
  final repo = status == null ? null : status['repo'] == true;
  final agents = data.feed?.subagents ?? const [];
  final tabs = [
    if (data.team != null) InspectorTab.team,
    for (final item in metered ? _tabs : _plainTabs)
      if ((item != InspectorTab.terminal || sheet || !data.shellDocked) &&
          (item != InspectorTab.git || repo != false) &&
          (item != InspectorTab.agents || agents.isNotEmpty || view.tab == InspectorTab.agents))
        item,
  ];
  return (tabs: tabs, tab: tabs.contains(view.tab) ? view.tab : InspectorTab.changes);
}

/// 看 diff、預覽、看子代理的過程時，電腦上的右側欄暫時放寬。
bool inspectorWide(InspectorView view, InspectorTab tab) => switch (tab) {
  InspectorTab.agents => view.agent != null,
  InspectorTab.changes => view.diff != null,
  InspectorTab.files => view.file != null,
  InspectorTab.git => view.commitFile != null,
  _ => false,
};

class Inspector extends StatefulWidget {
  const Inspector({super.key, required this.data, required this.view, required this.sheet, required this.onClose});

  final InspectorData data;
  final ValueNotifier<InspectorView> view;

  /// 手機的一頁；不然是電腦的右側欄。
  final bool sheet;
  final VoidCallback onClose;

  @override
  State<Inspector> createState() => _InspectorState();
}

class _InspectorState extends State<Inspector> {
  final _filePreview = FilePreviewController();

  /// 從 Diff 頂列點「查看整个文件」或「编辑文件」跳轉到「文件」預覽時記住來源，返回時直接回到原 Diff 而非掉回檔案樹。
  FileTarget? _fileContextTarget;
  ({ChangeScope scope, String diff})? _fileBackToDiff;
  int? _fileJumpLine;
  var _fileDirectEdit = false;
  var _fileEditToken = 0;
  var _guarding = false;

  void _clearFileJumpContext() {
    _fileContextTarget = null;
    _fileBackToDiff = null;
    _fileJumpLine = null;
    _fileDirectEdit = false;
  }

  @override
  void initState() {
    super.initState();
    widget.view.addListener(_onViewChanged);
  }

  @override
  void didUpdateWidget(Inspector old) {
    super.didUpdateWidget(old);
    if (old.view != widget.view) {
      old.view.removeListener(_onViewChanged);
      widget.view.addListener(_onViewChanged);
    }
  }

  @override
  void dispose() {
    widget.view.removeListener(_onViewChanged);
    _filePreview.dispose();
    super.dispose();
  }

  void _onViewChanged() {
    final current = widget.view.value;
    if (current.tab != InspectorTab.files ||
        current.file == null ||
        (_fileContextTarget != null && current.file != _fileContextTarget)) {
      _clearFileJumpContext();
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.view,
      _filePreview,
      widget.data.feed,
      widget.data.git,
      widget.data.space,
      widget.data.space.quota,
      widget.data.prefs,
    ]),
    builder: (context, _) => _build(context, widget.view.value),
  );

  void _patch(InspectorView Function(InspectorView view) change) => widget.view.value = change(widget.view.value);

  bool _isEditing(InspectorView current, InspectorTab tab) =>
      tab == InspectorTab.files && current.file != null && !current.file!.isPlan && _filePreview.editing;

  void _selectTab(InspectorTab next) {
    final current = widget.view.value;
    if (current.tab == next) return;
    if (_filePreview.editing && _filePreview.dirty) {
      if (_guarding) return;
      _guarding = true;
      unawaited(
        _filePreview
            .confirmLeave()
            .then((ok) {
              if (ok && mounted) {
                _clearFileJumpContext();
                _patch((view) => view.patch(tab: next));
              }
            })
            .whenComplete(() => _guarding = false),
      );
      return;
    }
    _clearFileJumpContext();
    _patch((view) => view.patch(tab: next));
  }

  void _stepBack() {
    final current = widget.view.value;
    final tab = inspectorTabs(widget.data, current, sheet: widget.sheet).tab;
    if (_isEditing(current, tab)) {
      if (_guarding) return;
      _guarding = true;
      if (_fileDirectEdit && _fileBackToDiff != null) {
        unawaited(
          _filePreview
              .confirmLeave()
              .then((ok) {
                if (ok && mounted) {
                  final origin = _fileBackToDiff!;
                  _clearFileJumpContext();
                  _patch(
                    (view) => view.patch(tab: InspectorTab.changes, scope: origin.scope, diff: origin.diff, file: null),
                  );
                }
              })
              .whenComplete(() => _guarding = false),
        );
        return;
      }
      unawaited(
        _filePreview.exitEditing().whenComplete(() {
          _guarding = false;
        }),
      );
      return;
    }
    if (tab == InspectorTab.files && _filePreview.canPop) {
      if (_guarding) return;
      _guarding = true;
      unawaited(
        _filePreview.popHistory().whenComplete(() {
          _guarding = false;
        }),
      );
      return;
    }
    if (tab == InspectorTab.files && _fileBackToDiff != null) {
      final origin = _fileBackToDiff!;
      _clearFileJumpContext();
      _patch((view) => view.patch(tab: InspectorTab.changes, scope: origin.scope, diff: origin.diff, file: null));
      return;
    }
    _patch(
      (view) => switch (tab) {
        InspectorTab.agents => view.patch(agent: null),
        InspectorTab.changes => view.patch(diff: null),
        InspectorTab.git => view.commitFile != null ? view.patch(commitFile: null) : view.patch(commit: null),
        InspectorTab.files => view.patch(file: null),
        _ => view,
      },
    );
  }

  void _requestClose() {
    if (_filePreview.editing && _filePreview.dirty) {
      if (_guarding) return;
      _guarding = true;
      unawaited(
        _filePreview
            .confirmLeave()
            .then((ok) {
              if (ok && mounted) widget.onClose();
            })
            .whenComplete(() => _guarding = false),
      );
      return;
    }
    widget.onClose();
  }

  Widget _build(BuildContext context, InspectorView current) {
    final data = widget.data;
    final sheet = widget.sheet;
    final c = TapTheme.colorsOf(context);
    final (:tabs, :tab) = inspectorTabs(data, current, sheet: sheet);
    final feed = data.feed;
    final timeline = feed != null && data.available ? feed.timeline : null;
    final status = data.git?.status;
    final git = status == null ? null : GitStatus.fromJson(status);
    final files = timeline == null ? null : sessionFiles(timeline);
    final chatEdits = timeline != null && git?.repo == false ? transcriptEdits(timeline) : const <ChatEdit>[];
    final agents = feed?.subagents ?? const [];
    final shells = [
      for (final shell in data.space.shells.values)
        if (shell.parent == data.session.id) shell,
    ];
    String count(InspectorTab item) => switch (item) {
      InspectorTab.agents => agents.isEmpty ? '' : '${agents.length}',
      InspectorTab.changes =>
        git?.repo == true
            ? (git!.files.isEmpty ? '' : '${git.files.length}${git.truncated ? '+' : ''}')
            : (chatEdits.isEmpty ? '' : '${chatEdits.length}'),
      InspectorTab.files =>
        files == null || files.made.length + files.plans.length == 0 ? '' : '${files.made.length + files.plans.length}',
      InspectorTab.terminal => shells.isEmpty ? '' : '${shells.length}',
      _ => '',
    };
    final label = [for (final item in tabs) tabLabel[item]].join('、');
    final tabRow = IconTabs<InspectorTab>(
      items: [for (final item in tabs) (id: item, label: tabLabel[item]!, icon: _tabIcon[item]!, count: count(item))],
      selected: tab,
      onSelect: _selectTab,
      label: label,
      sheet: sheet,
    );
    final body = KeyedSubtree(
      key: ValueKey(tab),
      child: switch (tab) {
        InspectorTab.changes => ChangesPanel(
          space: data.space,
          session: data.session.id,
          agent: data.session.agent,
          timeline: timeline,
          timelineLoading: feed != null && !feed.loaded,
          git: data.git,
          scope: current.scope,
          open: current.diff,
          sheet: sheet,
          working: data.working,
          compose: current.compose,
          prefs: data.prefs,
          onScope: (scope) => _patch((view) => view.patch(scope: scope, diff: null)),
          onOpen: (path) => _patch((view) => view.patch(diff: path)),
          onOpenInScope: (scope, diff) => _patch((view) => view.patch(scope: scope, diff: diff)),
          onPreview: (path) {
            final target = FileTarget.file(path);
            _fileContextTarget = target;
            _fileBackToDiff = current.diff != null ? (scope: current.scope, diff: current.diff!) : null;
            _fileJumpLine = null;
            _fileDirectEdit = false;
            _patch((view) => view.patch(tab: InspectorTab.files, file: target));
          },
          onOpenFile: (path, {bool edit = false, int? line}) {
            final target = FileTarget.file(path);
            _fileContextTarget = target;
            _fileBackToDiff = current.diff != null
                ? (scope: current.scope, diff: current.diff!)
                : (scope: current.scope, diff: path);
            _fileJumpLine = line;
            _fileDirectEdit = edit;
            if (edit) _fileEditToken++;
            _patch((view) => view.patch(tab: InspectorTab.files, file: target));
          },
          onOpenPullRequest: ({bool create = false}) => _patch(
            (view) => view.patch(
              tab: InspectorTab.git,
              commit: null,
              commitFile: null,
              openPullCreate: create ? view.openPullCreate + 1 : view.openPullCreate,
            ),
          ),
          onFillComposer: data.onFillComposer == null
              ? null
              : (text) {
                  if (sheet) widget.onClose();
                  data.onFillComposer!(text);
                },
          readOnly: data.readOnly,
          onMissing: data.onMissing,
          onReference: data.session.status == 'running' ? data.onReference : null,
          // 手機上收起這一頁回到輸入卡。
          onComments: data.onComments == null
              ? null
              : (text) {
                  if (!data.onComments!(text)) return false;
                  if (sheet) widget.onClose();
                  return true;
                },
        ),
        InspectorTab.result => PullLoader(
          space: data.space,
          session: data.session.id,
          git: data.git,
          // 「PR 与 CI」只在 git 倉庫裡讀（網頁端 Inspector 的 usePullInfo(…, tab === 'result' && git.repo)）。
          enabled: git?.repo == true,
          builder: (context, pull, reload) => ResultPanel(
            timeline: timeline,
            turn: current.result,
            sheet: sheet,
            pull: pull,
            space: data.space,
            session: data.session.id,
            onReloadPull: reload,
            readOnly: data.readOnly,
            onFillComposer: data.onFillComposer == null
                ? null
                : (text) {
                    if (sheet) widget.onClose();
                    data.onFillComposer!(text);
                  },
            onOpenGit: () => _patch((view) => view.patch(tab: InspectorTab.git)),
            onCommit: git?.repo == true
                ? (hash) => _patch((view) => view.patch(tab: InspectorTab.git, commit: hash, commitFile: null))
                : null,
            onLink: (url) => openUrl(context, url),
            onTurn: (turn) => _patch((view) => view.patch(result: turn)),
            onDiff: (prompt) =>
                _patch((view) => view.patch(tab: InspectorTab.changes, scope: ChangeScope.turn(prompt), diff: null)),
            onDiffFile: (prompt, path) =>
                _patch((view) => view.patch(tab: InspectorTab.changes, scope: ChangeScope.turn(prompt), diff: path)),
            // 帶上失敗的測試繼續、跳到對話裡那一步：手機上先收起這一頁，回到對話。
            actions: sheet
                ? ResultActions(
                    goal: data.result.goal,
                    busy: data.result.busy,
                    ports: data.result.ports,
                    // 預覽是全屏的一層，畫在會話畫面上：先收起這一頁。
                    onPreview: data.result.onPreview == null
                        ? null
                        : (port) {
                            widget.onClose();
                            data.result.onPreview!(port);
                          },
                    onCheck: data.result.onCheck,
                    onGoal: data.result.onGoal,
                    onRevise: data.result.onRevise == null
                        ? null
                        : (text) {
                            widget.onClose();
                            data.result.onRevise!(text);
                          },
                    onStep: data.result.onStep == null
                        ? null
                        : (item, step) {
                            widget.onClose();
                            data.result.onStep!(item, step);
                          },
                  )
                : data.result,
          ),
        ),
        InspectorTab.team => data.team?.call(context, _requestClose) ?? const SizedBox.shrink(),
        InspectorTab.details => DetailsPanel(
          session: data.session,
          timeline: timeline,
          git: git,
          outputs: files,
          projectPath: sessionWorkPath(data.session.worktree, data.project?.path, data.session.directory),
          sheet: sheet,
          space: data.space,
          statusLine: feed is TranscriptFeed ? feed.statusLine : null,
          overrides: data.overrides,
          agyAutoStatus: data.agyAutoStatus,
          sessionContextWindow: data.sessionContextWindow,
          models: data.models,
          windows: pacesOf(data.space.quota.value),
          working: data.working,
          more: feed?.more ?? false,
          prefs: data.prefs,
          // 跳到對話裡那一輪、打開「管理会话」：手機上先收起這一頁。
          onJump: data.onJump == null
              ? null
              : (key) {
                  if (sheet) widget.onClose();
                  data.onJump!(key);
                },
          onManage: data.onManage == null
              ? null
              : (page) {
                  if (sheet) widget.onClose();
                  data.onManage!(page);
                },
          onChanges: (path) => _patch(
            (view) => view.patch(
              tab: InspectorTab.changes,
              scope: git?.repo == false ? ChangeScope.chat : ChangeScope.git,
              diff: path,
            ),
          ),
          onFile: (file) => _patch((view) => view.patch(tab: InspectorTab.files, file: file)),
          onGit: git?.repo == true ? () => _patch((view) => view.patch(tab: InspectorTab.git)) : null,
        ),
        InspectorTab.files => FilesPanel(
          space: data.space,
          session: data.session.id,
          projectId: data.session.projectId,
          projectName: data.project?.name,
          files: files,
          view: current,
          sheet: sheet,
          onView: _patch,
          onAnnotate: data.onAnnotateFile,
          git: data.git,
          initialLine: (current.file == _fileContextTarget ? _fileJumpLine : null) ?? data.fileInitialLine,
          endLine: (current.file == _fileContextTarget && _fileJumpLine != null) ? null : data.fileEndLine,
          startEditing: current.file == _fileContextTarget && _fileDirectEdit,
          editToken: _fileEditToken,
          directEditBack: current.file == _fileContextTarget && _fileDirectEdit && _fileBackToDiff != null,
          readOnly: data.readOnly,
          previewController: _filePreview,
          onBack: current.file == _fileContextTarget && _fileBackToDiff != null ? _stepBack : null,
          backLabel: current.file == _fileContextTarget && _fileBackToDiff != null ? '回到改动' : null,
        ),
        InspectorTab.git => GitPanel(
          space: data.space,
          session: data.session.id,
          agent: data.session.agent,
          git: data.git,
          view: current,
          sheet: sheet,
          working: data.working,
          split: !sheet && (data.prefs?.diffSplit ?? false),
          onSplit: data.prefs == null ? null : (on) => data.prefs!.diffSplit = on,
          prefs: data.prefs,
          onView: _patch,
          // 處理衝突，或（compose）把焦點放進提交說明。
          onChanges: ({bool compose = false}) => _patch(
            (view) => view.patch(
              tab: InspectorTab.changes,
              scope: ChangeScope.git,
              diff: null,
              compose: compose ? view.compose + 1 : null,
            ),
          ),
          onMissing: data.onMissing,
          notice: data.gitNotice,
          readOnly: data.readOnly,
          onFillComposer: data.onFillComposer == null
              ? null
              : (text) {
                  if (sheet) widget.onClose();
                  data.onFillComposer!(text);
                },
        ),
        InspectorTab.agents when feed != null => SubagentsPanel(
          space: data.space,
          session: data.session.id,
          list: feed,
          open: current.agent,
          sheet: sheet,
          onOpen: (id) => _patch((view) => view.patch(agent: id)),
          onMissing: data.onMissing,
        ),
        InspectorTab.terminal => ShellsPanel(
          space: data.space,
          session: data.session,
          sheet: sheet,
          // 電腦的右側欄窄：終端的字小兩號（不小於 5）；手機的一頁照設定的字號。
          fontSize: math.max(
            5,
            (data.prefs?.terminalFontSize(touch: UiScale.touchOf(context)) ?? 12) - (sheet ? 0 : 2),
          ),
          onFontSize: data.prefs == null ? null : (size) => data.prefs!.terminalFontSizeValue = size,
        ),
        _ => Center(
          child: Text('尚未提供', style: TapText.sans(12.5357, height: 18.8, color: c.mutedFg)),
        ),
      },
    );
    // 二級子視圖判定（含檔案編輯模式）：Esc 與右滑先逐層退回上一級，頂層才關閉整個檢查器。
    final inEdit = _isEditing(current, tab);
    final opened = switch (tab) {
      InspectorTab.agents =>
        current.agent == null
            ? null
            : (agents.where((item) => item.id == current.agent).firstOrNull?.description ?? '').isNotEmpty
            ? agents.firstWhere((item) => item.id == current.agent).description
            : '子代理',
      InspectorTab.git =>
        current.commitFile != null
            ? splitPath(current.commitFile!).name
            : current.commit == null
            ? null
            : '提交 ${shortHash(current.commit!)}',
      InspectorTab.changes => current.diff == null ? null : splitPath(current.diff!).name,
      InspectorTab.files => switch (current.file) {
        null => null,
        final file when !file.isPlan => splitPath(_filePreview.currentPath ?? parsePreviewTarget(file.path!).path).name,
        final file => files?.plans.where((plan) => plan.key == file.key).firstOrNull?.title ?? '计划',
      },
      _ => null,
    };
    final hasSubView = inEdit || opened != null;
    if (!sheet) {
      return CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): hasSubView ? _stepBack : _requestClose},
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 分頁列（`.insp-head`）：44 高、左右 12、底下一條線。
            Container(
              height: 44 * desktopPx,
              padding: const EdgeInsets.symmetric(horizontal: 12 * desktopPx),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: c.border, width: desktopPx),
                ),
              ),
              child: tabRow,
            ),
            Expanded(child: body),
          ],
        ),
      );
    }
    final back = !hasSubView
        ? null
        : (
            label: inEdit
                ? (_fileDirectEdit && _fileBackToDiff != null ? '改动' : '预览')
                : tab == InspectorTab.git && current.commitFile != null
                ? '提交'
                : tab == InspectorTab.files && _filePreview.canPop
                ? '上一页'
                : tab == InspectorTab.files && _fileBackToDiff != null
                ? '改动'
                : tabLabel[tab]!,
            run: _stepBack,
          );
    return RouteBackScope(
      active: hasSubView,
      allPlatforms: true,
      onPop: _stepBack,
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): hasSubView ? _stepBack : _requestClose},
        // 自己不在 Tab 的順序裡（只是讓 Esc 收得起）。
        child: Focus(
          autofocus: true,
          skipTraversal: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _SheetHead(
                title: opened ?? label,
                tabs: opened == null ? tabRow : null,
                back: back,
                onClose: _requestClose,
              ),
              Expanded(child: body),
            ],
          ),
        ),
      ),
    );
  }
}

/// 手機那一頁上面的一列（`.insp-sheet .sheet-head`）：58 高（上面留 6、左右 10），底下一條線；第一層左邊是分頁（標題只給
/// 無障礙），第二層左邊是品牌色的「‹ 改动」、中間檔名。右邊都是關閉鍵（31.6 見方、18 的叉）。
class _SheetHead extends StatelessWidget {
  const _SheetHead({required this.title, required this.onClose, this.tabs, this.back});

  final String title;
  final Widget? tabs;
  final ({String label, VoidCallback run})? back;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final back = this.back;
    final close = TouchHitPad(
      minWidth: 36,
      minHeight: 36,
      child: InspIconButton(icon: TapIcon.x, label: '关闭', onTap: onClose),
    );
    final chromeLeading = WindowChrome.leadingOf(context);
    // 僅於 Mac 原生 App 窄視窗（< 768，有紅黃綠）收齊頂列高度為 46 * desktopPx 且去掉上方 6px 留白，對齊紅黃綠中心；網頁與 iOS 不變。
    final alignChrome = chromeLeading > 0 && UiScale.mobileOf(context);
    final leftPad = chromeLeading > 0 ? math.max(10.0, chromeLeading) : 10.0;
    return Container(
      height: alignChrome ? 46 * desktopPx : 58,
      decoration: BoxDecoration(
        color: c.bg,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: WindowDragStack(
        child: Padding(
          padding: EdgeInsets.fromLTRB(leftPad, alignChrome ? 0 : 6, 10, 0),
          child: back == null
              ? Row(
                  children: [
                    Expanded(
                      child: Semantics(header: true, label: title, child: tabs ?? const SizedBox()),
                    ),
                    const SizedBox(width: 12),
                    close,
                  ],
                )
              : Stack(
                  alignment: Alignment.center,
                  children: [
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Semantics(
                        container: true,
                        button: true,
                        label: '返回${back.label}',
                        onTap: back.run,
                        excludeSemantics: true,
                        child: TouchHitPad(
                          minHeight: 36,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: back.run,
                            child: Container(
                              height: 34 * 13 / 14,
                              padding: const EdgeInsets.fromLTRB(2, 0, 10, 0),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  TapIconView(TapIcon.chevronLeft, size: 20, color: c.brand),
                                  const SizedBox(width: 1),
                                  Text(back.label, style: TapText.sans(13, height: 19.5, color: c.brand)),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 84),
                      child: IgnorePointer(
                        ignoring: WindowChrome.isMacOS,
                        child: Semantics(
                          header: true,
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w600, color: c.fg),
                          ),
                        ),
                      ),
                    ),
                    Align(alignment: Alignment.centerRight, child: close),
                  ],
                ),
        ),
      ),
    );
  }
}

/// 打開手機的右側欄（從右側推入、佔滿畫面的一頁）。[data] 由會話畫面每次畫完更新；[view] 是這個會話的分頁與範圍。
/// 傳回推進去的那一頁（從右緣拉出時，手勢直接推著它的進場動畫走）。
/// [start] 是從螢幕右緣拉出、放手時已經拉出的比例：從那裡接著滑到定位（推入一頁時 Navigator 會取消手指，所以拉的途中
/// 畫在會話畫面裡，放手才推入）。
InspectorRoute showInspectorSheet(
  BuildContext context, {
  required ValueListenable<InspectorData> data,
  required ValueNotifier<InspectorView> view,
  double? start,
  double gestureVelocity = 0,
  double? gestureExtent,
}) {
  final route = InspectorRoute(
    data: data,
    view: view,
    theme: TapTheme.of(context),
    start: start,
    gestureVelocity: gestureVelocity,
    gestureExtent: gestureExtent,
  );
  Navigator.of(context).push(route);
  return route;
}

class InspectorRoute extends PageRoute<void> with PanelGestureRoute<void> {
  InspectorRoute({
    required this.data,
    required this.view,
    required this.theme,
    this.start,
    this.gestureVelocity = 0,
    this.gestureExtent,
  });

  final ValueListenable<InspectorData> data;
  final ValueNotifier<InspectorView> view;
  final TapTheme theme;

  /// 從右緣拉出、放手時已經拉出的比例：從那裡照手指的位置接著滑（不套進場的曲線，免得放手時跳一下）。
  final double? start;
  final double gestureVelocity;
  final double? gestureExtent;

  @override
  double? get panelEntranceStart => start;
  @override
  double get panelEntranceVelocity => gestureVelocity;
  @override
  double get panelEntranceExtent => gestureExtent ?? 400;

  @override
  bool get opaque => false;

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  bool get maintainState => true;

  // 推入照 `dialog.sheet.is-right` 的 `panel-in var(--dur-panel) var(--ease)`（官方 280ms，主題可以改）。
  @override
  Duration get transitionDuration => TapMotion.panel;

  @override
  Duration get reverseTransitionDuration => TapMotion.normal;

  @override
  TickerFuture didPush() {
    // 從右緣拉出：從手指放開的位置接著滑。
    if (start != null) controller?.value = start!.clamp(0, 1);
    return super.didPush();
  }

  // 外層有主題就照現在的（設定裡換了深淺、系統換了深淺色，開著的這一頁跟著換）。
  Widget _themed(BuildContext context, Widget child) => _themedWith(TapTheme.liveOf(context, theme), child);

  Widget _themedWith(TapTheme theme, Widget child) => TapTheme(
    colors: theme.colors,
    shadows: theme.shadows,
    dark: theme.dark,
    tones: theme.tones,
    look: theme.look,
    child: DefaultTextStyle(
      style: TextStyle(
        color: theme.colors.fg,
        fontSize: 13,
        fontFamily: TapText.sansFamily,
        fontFamilyFallback: TapText.sansFallback,
        decoration: TextDecoration.none,
        leadingDistribution: TextLeadingDistribution.even,
      ),
      child: child,
    ),
  );

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) => _themed(
    context,
    ValueListenableBuilder<InspectorData>(
      valueListenable: data,
      builder: (context, current, _) {
        final c = TapTheme.colorsOf(context);
        final media = MediaQuery.of(context);
        final bottomInset = math.max(media.padding.bottom, media.viewInsets.bottom);
        // 手機的右側欄是 `dialog.sheet.insp-sheet`：主體捲動畫布與頂列統一照 --bg，讓內部卡片（--panel-bg）自然浮起；
        // 主題寫了 --panel-backdrop 時後面是毛玻璃（見 ui/theme_surface.dart）。
        // 外層統一扣除頂部狀態列、底部安全區與鍵盤高度，並向子樹清零 bottom viewInsets 與上下安全區，
        // 避免子頁重複計算鍵盤高度產生雙倍留白，也避免無鍵盤時底部控件貼到 Home Indicator。
        return GlassContainer(
          decoration: surfaceDecoration(
            context,
            paint: ThemePaints.of(context).panel,
            color: c.bg,
            border: Border(left: BorderSide(color: c.border)),
          ),
          padding: EdgeInsets.only(top: media.padding.top, bottom: bottomInset),
          child: MediaQuery(
            data: media.copyWith(
              padding: media.padding.copyWith(top: 0, bottom: 0),
              viewPadding: media.viewPadding.copyWith(top: 0, bottom: 0),
              viewInsets: media.viewInsets.copyWith(bottom: 0),
            ),
            child: Inspector(data: current, view: view, sheet: true, onClose: () => Navigator.of(context).pop()),
          ),
        );
      },
    ),
  );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    // 遮罩：淺色暖黑 0.3、深色黑色 0.55（`.sheet-backdrop`），跟著頁面拉出、推回去淡入淡出。
    final scrim = TapTheme.liveOf(context, theme).dark ? const Color(0x8c000000) : const Color(0x4d141413);
    final curved = panelLinearMotion
        ? animation
        : CurvedAnimation(parent: animation, curve: tapEase, reverseCurve: Curves.easeIn);
    return Stack(
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: FadeTransition(
              opacity: animation,
              child: ColoredBox(color: scrim),
            ),
          ),
        ),
        SlideTransition(
          position: Tween(begin: const Offset(1, 0), end: Offset.zero).animate(curved),
          child: PanelSwipeBack(
            route: this,
            canSwipe: () => popDisposition != RoutePopDisposition.doNotPop,
            onInterceptSwipe: () => navigator?.maybePop(),
            child: child,
          ),
        ),
      ],
    );
  }
}

/// 從螢幕右緣往左拉、還沒放手時的那一頁（畫在會話畫面裡）：跟推入的那一頁一樣的樣子與遮罩，照拉出的比例移進來。
class InspectorPreview extends StatelessWidget {
  const InspectorPreview({super.key, required this.fraction, required this.data, required this.view});

  final double fraction;
  final InspectorData data;
  final ValueNotifier<InspectorView> view;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final media = MediaQuery.of(context);
    final bottomInset = math.max(media.padding.bottom, media.viewInsets.bottom);
    final scrim = theme.dark ? const Color(0x8c000000) : const Color(0x4d141413);
    final shown = fraction.clamp(0.0, 1.0);
    return Stack(
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: Opacity(
              opacity: shown,
              child: ColoredBox(color: scrim),
            ),
          ),
        ),
        Positioned.fill(
          child: FractionalTranslation(
            translation: Offset(1 - shown, 0),
            child: IgnorePointer(
              child: DefaultTextStyle.merge(
                style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
                child: GlassContainer(
                  decoration: surfaceDecoration(
                    context,
                    paint: ThemePaints.of(context).panel,
                    color: c.bg,
                    border: Border(left: BorderSide(color: c.border)),
                  ),
                  padding: EdgeInsets.only(top: media.padding.top, bottom: bottomInset),
                  // 拉的途中不開網頁、PDF 的框（WebView），放手推入那一頁才開。
                  child: MediaQuery(
                    data: media.copyWith(
                      padding: media.padding.copyWith(top: 0, bottom: 0),
                      viewPadding: media.viewPadding.copyWith(top: 0, bottom: 0),
                      viewInsets: media.viewInsets.copyWith(bottom: 0),
                    ),
                    child: FrameStill(
                      child: Inspector(data: data, view: view, sheet: true, onClose: () {}),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 電腦上的右側欄（`aside.inspector`）：卡片四周留 8 露出會話的底色；左邊那 8 是拖寬的把手（線畫在空隙中間）。[floating]
/// 時浮在對話上面，陰影深一點。拖寬時這一欄（與對話）的寬度不變，卡片貼著右邊照拖的寬度畫（變寬時蓋過對話的邊），放手才
/// 換這一欄的寬度、對話排一次（inspector.css 的 `.insp.is-dragging`）。
class InspectorPanel extends StatefulWidget {
  const InspectorPanel({
    super.key,
    required this.data,
    required this.view,
    required this.room,
    required this.floating,
    required this.onClose,
    this.viewport,
    this.leaving = false,
  });

  final InspectorData data;
  final ValueNotifier<InspectorView> view;

  /// 會話區的寬（CSS 像素）：放寬時算最寬到多少。
  final double room;

  /// 視窗的寬（CSS 像素）：浮層放寬時最寬到視窗寬減 48。沒給時照會話區。
  final double? viewport;
  final bool floating;
  final VoidCallback onClose;

  /// 正在收起：卡片滑出去、淡出（150 毫秒），不接受點按。
  final bool leaving;

  @override
  State<InspectorPanel> createState() => _InspectorPanelState();
}

class _InspectorPanelState extends State<InspectorPanel> {
  /// 拖動左緣時的寬度（CSS 像素）；放開才存。
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final shadows = TapTheme.of(context).shadows;
    final prefs = widget.data.prefs;
    final viewport = widget.viewport ?? widget.room;
    return ListenableBuilder(
      listenable: Listenable.merge([widget.view, ?prefs]),
      builder: (context, _) {
        final view = widget.view.value;
        final (:tabs, :tab) = inspectorTabs(widget.data, view);
        final wide = inspectorWide(view, tab);
        final split = prefs?.diffSplit ?? false;
        final normal = prefs?.inspectorWidth ?? 320;
        final card = inspectorCardWidth(
          width: normal,
          wide: wide,
          wideWidth: prefs?.inspectorWideWidth,
          floating: widget.floating,
          split: split,
          viewport: viewport,
          room: widget.room,
        );
        final range = wide
            ? inspectorWideRange(viewport: viewport, room: widget.room, floating: widget.floating, split: split)
            : (min: 260.0, max: 520.0);
        final drawn = _dragging ?? card;
        void commit(double width) {
          if (prefs == null) return;
          if (wide) {
            prefs.inspectorWideWidth = width;
          } else {
            prefs.inspectorWidth = width;
          }
        }

        // 主題的掛勾樣式（`[data-part="panel"]`，電腦版右側欄這張卡片 `.inspector > .insp`）：底、框、圓角、陰影。
        final panel = ThemePart(
          part: 'panel',
          effects: false,
          builder: (context, part) {
            final border = Border.all(color: c.border, width: desktopPx);
            final radius = BorderRadius.circular(TapSizes.radiusLg * desktopPx);
            final outer = widget.floating ? shadows.shadowOverlay : shadows.shadowFloat;
            final inset = widget.floating ? shadows.overlayInset : shadows.floatInset;
            return Container(
              clipBehavior: Clip.antiAlias,
              decoration: part.isEmpty
                  ? BoxDecoration(color: c.bg, border: border, borderRadius: radius, boxShadow: outer).withInset(inset)
                  : PartSurface(
                      part,
                      color: c.bg,
                      border: border,
                      radius: radius,
                      shadows: outer,
                      inset: inset,
                      current: c.fg,
                      scale: desktopPx,
                    ).decoration(context),
              child: Inspector(data: widget.data, view: widget.view, sheet: false, onClose: widget.onClose),
            );
          },
        );
        return SizedBox(
          width: (card + panelGutter) * desktopPx,
          child: InspectorSlide(
            leaving: widget.leaving,
            child: IgnorePointer(
              ignoring: widget.leaving,
              // Tab 先走完面板裡的分頁與內容，再到拖寬的把手（網頁端的 DOM 順序；把手從上到下，照位置排會排在最前面）。
              child: FocusTraversalGroup(
                policy: OrderedTraversalPolicy(),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Positioned(
                      top: 8 * desktopPx,
                      right: 8 * desktopPx,
                      bottom: 8 * desktopPx,
                      width: drawn * desktopPx,
                      child: FocusTraversalOrder(
                        order: const NumericFocusOrder(1),
                        child: FocusTraversalGroup(child: panel),
                      ),
                    ),
                    if (!widget.leaving)
                      Positioned(
                        left: (card - drawn) * desktopPx,
                        top: 0,
                        bottom: 0,
                        width: 8 * desktopPx,
                        child: FocusTraversalOrder(
                          order: const NumericFocusOrder(2),
                          child: ResizeHandle(
                            label: '调整右侧栏宽度',
                            bar: ResizeBar.gutter,
                            px: desktopPx,
                            value: drawn,
                            onStart: () => setState(() => _dragging = card),
                            // 右側欄的左緣：往左拖變寬。
                            onDrag: (dx) => setState(
                              () => _dragging = ((_dragging ?? card) - dx / desktopPx).clamp(range.min, range.max),
                            ),
                            onEnd: () {
                              final width = _dragging;
                              setState(() => _dragging = null);
                              if (width != null && width.round() != card.round()) commit(width.roundToDouble());
                            },
                            // 雙擊：平常回到 320，放寬時回到預設的放寬。
                            onReset: () {
                              if (wide) {
                                prefs?.inspectorWideWidth = null;
                              } else {
                                prefs?.inspectorWidth = 320;
                              }
                            },
                            // 方向鍵：← 變寬、→ 變窄，每次 16。
                            onStep: (step) => commit((card - step * 16).clamp(range.min, range.max).roundToDouble()),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 右側欄打開時卡片從右邊 16 滑進來、淡入（200 毫秒、--ease），收起時滑出去、淡出（150 毫秒、ease-in）
/// （inspector.css 的 inspector-in、inspector-out）；要求減少動態效果時不動。
class InspectorSlide extends StatefulWidget {
  const InspectorSlide({super.key, required this.leaving, required this.child});

  final bool leaving;
  final Widget child;

  @override
  State<InspectorSlide> createState() => _InspectorSlideState();
}

class _InspectorSlideState extends State<InspectorSlide> with SingleTickerProviderStateMixin {
  late final _motion = AnimationController(
    vsync: this,
    duration: TapMotion.normal,
    reverseDuration: TapMotion.fast,
    value: widget.leaving ? 1 : 0,
  );

  @override
  void initState() {
    super.initState();
    if (!widget.leaving) _motion.forward();
  }

  @override
  void didUpdateWidget(InspectorSlide old) {
    super.didUpdateWidget(old);
    if (widget.leaving && !old.leaving) _motion.reverse();
    if (!widget.leaving && old.leaving) _motion.forward();
  }

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return widget.child;
    final curve = CurvedAnimation(parent: _motion, curve: tapEase, reverseCurve: Curves.easeIn.flipped);
    return AnimatedBuilder(
      animation: curve,
      builder: (context, child) => Opacity(
        opacity: curve.value.clamp(0.0, 1.0),
        child: Transform.translate(offset: Offset(16 * desktopPx * (1 - curve.value), 0), child: child),
      ),
      child: widget.child,
    );
  }
}
