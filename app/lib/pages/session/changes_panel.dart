// 右側欄的「改动」（參考 Claude Code、Codex、Cursor、Conductor 的審閱面板）。對應 web/src/ChangesPanel.tsx、ChangeScopes.tsx
// 與 inspector.css、styles.css 的 .changes-*：
// - 頂上一排範圍（上一轮｜未提交｜对比分支｜这段对话，設定頁的分段選擇），看著某一輪時下面一列前後翻到改過檔案的那幾輪。
// - 預設看工作區裡還沒提交的改動（以 git 為準，連 CLI 用指令改的檔案都看得到），也可以對比預設分支，或只看這段對話、
//   上一輪、某一輪的編輯。點檔案看 diff；每個檔案可以勾「已看」（增刪行數變了自動取消，存在這台裝置）。
// - git 範圍是提交工具（commit_box.dart）：勾選要提交的檔案、「⋯」放弃更改或解決衝突、底部寫說明提交；合併或變基停在一半時
//   頂部是橫幅。修改過的檔案每一段上方可以「撤销这段」。
// - 點 diff 的行號在那一行寫評論（或只把「檔案:行號」放進輸入卡），評論攢在面板底部，寫好了一起放進輸入卡
//   （diff_notes.dart、logic/diff_comments.dart）；檔案清單上寫著這個檔案有幾條評論。
// - git 範圍的檔案長按（手機）、右鍵（電腦）打開跟「⋯」同一個選單。
// - 「交叉审查」打開 review_sheet.dart（請另一個 CLI 唯讀地審查，意見變成行內評論）。
import 'dart:math' as math;

import 'package:flutter/rendering.dart' show OverflowBoxFit;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/models.dart' show Json;
import '../../logic/diff.dart';
import '../../logic/diff_comments.dart';
import '../../logic/git.dart';
import '../../logic/git_errors.dart';
import '../../logic/inspector.dart';
import '../../logic/session_list.dart' show latestOf;
import '../../logic/transcript.dart';
import '../../logic/turn_result.dart' show roundPrompts;
import '../../state/diff_notes.dart';
import '../../state/git_feed.dart';
import '../../state/git_runner.dart';
import '../../state/prefs.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/context_menu.dart' as context_menu;
import '../../ui/controls.dart' show TapButton, TapTextButton, TouchHitPad;
import '../../ui/drop_menu.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/git_notice.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/sheet.dart';
import '../../ui/theme_part.dart';
import '../../ui/toast.dart' show showToast;
import '../../ui/ui_scale.dart';
import '../review_sheet.dart';
import 'commit_box.dart';
import 'composer.dart' show agentName;
import 'diff_notes.dart';
import 'diff_view.dart';
import 'inspector_parts.dart';

/// 這台裝置的「已看」（沒有偏好可存時只記在記憶體裡）。
final _memoryReviewed = <String, Map<String, String>>{};

/// 還沒送出的行內評論草稿（依「會話\n路徑」暫存於記憶體，切換分頁或翻檔回來不遺失）。
final _noteDrafts = <String, _NoteTarget>{};

/// 推送／拉取失敗的持久化恢復狀態（依會話暫存，不隨提交後工作區變乾淨卸載 CommitArea 而蒸發）。
final _recoveryFailures = <String, GitFailure>{};
final _recoveryChoices = <String, Json>{};

/// Diff 是否自動折行（預設折行，可一鍵切換為橫向捲動）。
var _diffWrap = true;

Map<String, String> _loadReviewed(Prefs? prefs, String session) =>
    prefs == null ? (_memoryReviewed[session] ?? const {}) : (prefs.reviewed[session]?.files ?? const {});

void _saveReviewed(Prefs? prefs, String session, Map<String, String> files) {
  if (prefs == null) {
    _memoryReviewed[session] = files;
  } else {
    prefs.reviewed = savedReviewed(prefs.reviewed, session, files, DateTime.now().millisecondsSinceEpoch);
  }
}

/// 清單的一列：git 的改動（有 kind），或對話裡的編輯（沒有）。
typedef _Row = ({String path, int added, int removed, String? kind, bool binary, GitFile? git});

/// 正在寫的評論：畫在 diff 的哪一行（DiffRow.key，對不上那一行的評論是 loose:id）、寫的是哪一行。
typedef _NoteTarget = ({String key, String path, int line, bool removed, String code, String? id, String note});

class ChangesPanel extends StatefulWidget {
  const ChangesPanel({
    super.key,
    required this.space,
    required this.session,
    required this.agent,
    required this.timeline,
    required this.timelineLoading,
    required this.git,
    required this.scope,
    required this.open,
    required this.sheet,
    required this.working,
    required this.compose,
    required this.onScope,
    required this.onOpen,
    required this.onPreview,
    required this.onMissing,
    this.onReference,
    this.onComments,
    this.onOpenInScope,
    this.prefs,
  });

  /// 「只引用行号」：把「檔案:L行號」放進輸入卡。
  final ValueChanged<String>? onReference;

  /// 攢著的評論整理成一段話放進輸入卡；放不進去（沒有輸入卡）時傳回 false，評論留著。會話結束了是 null。
  final bool Function(String text)? onComments;

  /// 跨範圍切換並直接打開某檔案（供評論托盤跨範圍定位）。
  final void Function(ChangeScope scope, String? diff)? onOpenInScope;

  final ServerSpace space;
  final String session;
  final String agent;

  /// 讀得到對話紀錄時才有（「这段对话」「上一轮」靠它）。
  final Timeline? timeline;

  /// 對話紀錄還在讀（讀完仍然沒有時，這段對話、上一輪等範圍就是空的）。
  final bool timelineLoading;

  /// 工作目錄的 git 狀態（看得到這個會話時才有）。
  final GitFeed? git;
  final ChangeScope scope;

  /// 正在看 diff 的檔案。
  final String? open;

  /// 手機的面板（返回鍵與檔名在面板標題列）；不然是電腦的右側欄。
  final bool sheet;

  /// CLI 正在工作：提交、撤銷時提醒一行（不擋）。
  final bool working;

  /// 「提交代码…」打開時換一個值：把焦點放進提交說明。
  final int compose;
  final ValueChanged<ChangeScope> onScope;
  final ValueChanged<String?> onOpen;
  final ValueChanged<String> onPreview;
  final ValueChanged<String> onMissing;
  final Prefs? prefs;

  @override
  State<ChangesPanel> createState() => _ChangesPanelState();
}

class _ChangesPanelState extends State<ChangesPanel> {
  late final _runner = GitRunner(widget.space, widget.session, widget.git);
  late var _reviewed = _loadReviewed(widget.prefs, widget.session);
  late final _scroll = ScrollController(initialScrollOffset: recallScroll(widget.session, 'changes'));
  late final _notes = DiffNotes.of(widget.prefs, widget.session);

  /// 正在寫的評論（以會話＋路徑暫存於記憶體，切分頁回來不遺失）。
  _NoteTarget? _noting;

  /// 剛從暫存還原出來的評論草稿不自動搶鍵盤焦點；手動點行號新開時才自動聚焦。
  var _notingAutofocus = true;

  /// 從評論托盤點擊某條評論後等待錨定捲動的評論 ID。
  String? _pendingCommentId;
  final _commentKeys = <String, GlobalKey>{};

  GlobalKey _commentKey(String id) => _commentKeys.putIfAbsent(id, GlobalKey.new);

  String _draftKey(String path) => '${widget.session}\n$path';

  GitFailure? get _recoveryFailure => _recoveryFailures[widget.session];
  Json? get _recoveryChoice => _recoveryChoices[widget.session];

  void _setRecoveryFailure(GitFailure? value) {
    if (value == null) {
      _recoveryFailures.remove(widget.session);
    } else {
      _recoveryFailures[widget.session] = value;
    }
    if (mounted) setState(() {});
  }

  void _setRecoveryChoice(Json? value) {
    if (value == null) {
      _recoveryChoices.remove(widget.session);
    } else {
      _recoveryChoices[widget.session] = value;
    }
    if (mounted) setState(() {});
  }

  void _clearRecovery() {
    _recoveryFailures.remove(widget.session);
    _recoveryChoices.remove(widget.session);
    if (mounted) setState(() {});
  }

  void _restoreDraft(String? path) {
    if (path == null) {
      _noting = null;
      return;
    }
    final saved = _noteDrafts[_draftKey(path)];
    if (saved != null && saved.note.trim().isNotEmpty) {
      _noting = saved;
      _notingAutofocus = false;
    } else {
      _noting = null;
    }
  }

  void _clearDraft(String path) => _noteDrafts.remove(_draftKey(path));

  void _updateDraft(_NoteTarget target, String text) {
    final updated = (
      key: target.key,
      path: target.path,
      line: target.line,
      removed: target.removed,
      code: target.code,
      id: target.id,
      note: text,
    );
    _noting = updated;
    if (text.trim().isEmpty) {
      _noteDrafts.remove(_draftKey(target.path));
    } else {
      _noteDrafts[_draftKey(target.path)] = updated;
    }
  }

  /// 「对比分支」：還沒讀到是 null；讀到了但沒有可比的分支時 [_branchNone]。
  BranchChanges? _branch;
  var _branchNone = false;
  var _branchLoading = false;
  String? _branchError;
  int? _branchRevision;

  /// 打開的檔案的 diff（git 範圍）：哪個檔案、跟哪裡比、讀到的內容或錯誤，以及已解析的結構快取（避免輸入評論時每格重新解析字串）。
  ({String path, bool branch, int revision})? _diffKey;
  ({String text, bool truncated})? _diff;
  String? _diffError;
  String? _parsedDiffSource;
  ({List<Hunk> hunks, bool binary})? _parsedDiffCache;

  ({List<Hunk> hunks, bool binary}) _parseDiff(String text) {
    final cached = _parsedDiffCache;
    if (cached != null && (identical(_parsedDiffSource, text) || _parsedDiffSource == text)) {
      return cached;
    }
    final parsed = parseUnifiedDiff(text);
    _parsedDiffSource = text;
    _parsedDiffCache = parsed;
    return parsed;
  }

  @override
  void initState() {
    super.initState();
    _restoreDraft(widget.open);
    widget.git?.addListener(_gitChanged);
    _runner.addListener(_gitChanged);
    _notes.addListener(_gitChanged);
    _scroll.addListener(() {
      if (widget.open == null && _scroll.hasClients) rememberScroll(widget.session, 'changes', _scroll.offset);
    });
  }

  @override
  void didUpdateWidget(ChangesPanel old) {
    super.didUpdateWidget(old);
    if (old.git != widget.git) {
      old.git?.removeListener(_gitChanged);
      widget.git?.addListener(_gitChanged);
      _runner.feed = widget.git;
    }
    if (old.open != widget.open) {
      _restoreDraft(widget.open);
    }
    // 看 diff 時從頂端開始（跳轉定位某條評論時交給評論錨點捲動）；回到清單捲回原處。
    if (old.open != widget.open && _scroll.hasClients && _pendingCommentId == null) {
      final top = widget.open == null ? recallScroll(widget.session, 'changes') : 0.0;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients && _pendingCommentId == null) {
          _scroll.jumpTo(top.clamp(0, _scroll.position.maxScrollExtent));
        }
      });
    }
  }

  @override
  void dispose() {
    widget.git?.removeListener(_gitChanged);
    _runner.removeListener(_gitChanged);
    _notes.removeListener(_gitChanged);
    _runner.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _gitChanged() {
    if (mounted) setState(() {});
  }

  /// 這一份，或讀不到時上一次讀到的（GitFeed.remembered）：讀取失敗時照樣列出上一次的改動，另外寫讀不到最新的。
  GitStatus? get _status => switch (widget.git?.remembered) {
    final json? => GitStatus.fromJson(json),
    null => null,
  };

  /// 讀「对比分支」（git 倉庫才有；改動一變就重讀）。
  void _loadBranch(GitStatus? status) {
    final revision = widget.git?.revision;
    if (status == null || !status.repo || _branchLoading || _branchRevision == revision) return;
    _branchRevision = revision;
    _branchLoading = true;
    gitGet<Object?>(widget.space, '${gitBase(widget.session)}/compare').then(
      (json) {
        if (!mounted) return;
        setState(() {
          _branchLoading = false;
          _branchError = null;
          _branchNone = json is! Map;
          _branch = json is Map ? BranchChanges.fromJson(json.cast<String, dynamic>()) : null;
        });
      },
      onError: (Object error) {
        if (!mounted) return;
        setState(() {
          _branchLoading = false;
          _branchError = '$error';
        });
      },
    );
  }

  /// 讀打開的檔案的 diff（相對 HEAD，或對比分支時相對分岔點）；改動變了重讀。
  void _loadDiff(String? path, bool branch) {
    final revision = widget.git?.revision ?? 0;
    if (path == null) {
      _diffKey = null;
      return;
    }
    final key = (path: path, branch: branch, revision: revision);
    if (_diffKey == key) return;
    final fresh = _diffKey?.path != path || _diffKey?.branch != branch;
    _diffKey = key;
    if (fresh) {
      _diff = null;
      _diffError = null;
      _parsedDiffSource = null;
      _parsedDiffCache = null;
    }
    gitGet<Map<String, dynamic>>(
      widget.space,
      '${gitBase(widget.session)}/diff?path=${Uri.encodeQueryComponent(path)}${branch ? '&base=branch' : ''}',
    ).then(
      (json) {
        if (!mounted || _diffKey != key) return;
        setState(() {
          _diff = (text: json['text'] as String? ?? '', truncated: json['truncated'] == true);
          _diffError = null;
        });
      },
      onError: (Object error) {
        if (!mounted || _diffKey != key) return;
        setState(() => _diffError = '$error');
      },
    );
  }

  bool _isReviewed(String scope, _Row file) =>
      _reviewed['$scope\n${file.path}'] == reviewMark(kind: file.kind, added: file.added, removed: file.removed);

  void _toggleReviewed(String scope, _Row file) {
    final id = '$scope\n${file.path}';
    final mark = reviewMark(kind: file.kind, added: file.added, removed: file.removed);
    final next = {..._reviewed};
    if (next[id] == mark) {
      next.remove(id);
    } else {
      next[id] = mark;
    }
    setState(() => _reviewed = next);
    _saveReviewed(widget.prefs, widget.session, next);
  }

  /// 數字已經變了的標記直接刪掉，之後改回原樣也不會再算已看。
  void _prune(String scope, List<_Row> files, bool complete) {
    final next = staleRemoved(_reviewed, scope, [
      for (final file in files) (path: file.path, kind: file.kind, added: file.added, removed: file.removed),
    ], complete: complete);
    if (identical(next, _reviewed)) return;
    _reviewed = next;
    _saveReviewed(widget.prefs, widget.session, next);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final timeline = widget.timeline;
    final git = _status;
    _loadBranch(git);
    final last = timeline == null ? null : lastPrompt(timeline);
    final scope = widget.scope;
    // 不是 git 倉庫時退回這段對話的編輯；沒有可以對比的分支時退回未提交的改動。
    final effective = (scope.kind == ScopeKind.git || scope.kind == ScopeKind.branch) && git != null && !git.repo
        ? ChangeScope.chat
        : scope.kind == ScopeKind.branch && _branchNone
        ? ChangeScope.git
        : scope;
    final prompt = switch (effective.kind) {
      ScopeKind.turn => effective.prompt,
      ScopeKind.last => last,
      _ => null,
    };
    final edits = timeline == null
        ? const <ChatEdit>[]
        : effective.kind == ScopeKind.chat
        ? transcriptEdits(timeline)
        : prompt != null
        ? transcriptEdits(timeline, prompt: prompt)
        : const <ChatEdit>[];
    final fromGit = effective.kind == ScopeKind.git || effective.kind == ScopeKind.branch;
    _Row fromFile(GitFile file) =>
        (path: file.path, added: file.added, removed: file.removed, kind: file.kind, binary: file.binary, git: file);
    final List<_Row> files = switch (effective.kind) {
      ScopeKind.git => [for (final file in conflictsFirst(git?.files ?? const [])) fromFile(file)],
      ScopeKind.branch => [for (final file in _branch?.files ?? const <GitFile>[]) fromFile(file)],
      _ => [
        for (final edit in edits)
          (path: edit.path, added: edit.added, removed: edit.removed, kind: null, binary: false, git: null),
      ],
    };
    final gitScope = effective.kind == ScopeKind.git && git?.repo == true;
    // 這一次讀不到（沿用上一次的、或重新讀取失敗）時清單可能不是現在的：提交、放弃更改、解決衝突、撤销这段、繼續或中止
    // 合併都停用（後端放弃更改前會重讀，重讀成功時放弃的是畫面上沒看到的最新改動）；重試成功後恢復。
    final stale = gitScope && widget.git?.error != null;
    final committing = gitScope && git?.operation == null && !stale;
    final selection = CommitSelection(widget.session, git?.files ?? const []);
    final ready = switch (effective.kind) {
      ScopeKind.git => git != null,
      ScopeKind.branch => _branch != null,
      _ => timeline != null || !widget.timelineLoading,
    };
    // 讀 git 失敗（例如逾時）：顯示錯誤與重試，不要一直停在「正在读取」。
    final failure = switch (effective.kind) {
      ScopeKind.git => git == null ? widget.git?.error : null,
      ScopeKind.branch => widget.git?.error ?? _branchError,
      _ => null,
    };
    final truncated = switch (effective.kind) {
      ScopeKind.git => git?.truncated ?? false,
      ScopeKind.branch => _branch?.truncated ?? false,
      _ => false,
    };
    final current = widget.open == null ? null : files.where((file) => file.path == widget.open).firstOrNull;
    final reviewScope = prompt != null ? 'turn:$prompt' : effective.kind.name;
    if (ready && failure == null) _prune(reviewScope, files, !truncated);
    final seen = files.where((file) => _isReviewed(reviewScope, file)).length;
    // 打開的檔案已經不在清單裡（例如已經提交）：回到清單。
    if (ready && widget.open != null && current == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.open != null) widget.onOpen(null);
      });
    }
    _loadDiff(fromGit && current != null ? current.path : null, effective.kind == ScopeKind.branch);
    final split = !widget.sheet && (widget.prefs?.diffSplit ?? false);
    final currentIndex = current == null ? -1 : files.indexWhere((file) => file.path == current.path);
    final prevPath = currentIndex > 0 ? files[currentIndex - 1].path : null;
    final nextPath = currentIndex >= 0 && currentIndex < files.length - 1 ? files[currentIndex + 1].path : null;
    return LayoutBuilder(
      builder: (context, box) {
        final narrow = box.maxWidth / k < splitMinWidth;
        Widget? toggle;
        if (!widget.sheet) {
          toggle = SplitToggle(
            split: split,
            narrow: narrow,
            onSplit: (on) => setState(() => widget.prefs?.diffSplit = on),
            onExpand: current == null ? null : () => _openSplitSheet(current, fromGit, edits),
          );
        }
        final body = <Widget>[];
        if (current != null) {
          body.add(
            _FileHead(
              file: current,
              sheet: widget.sheet,
              toggle: toggle,
              wrap: _diffWrap,
              onToggleWrap: () => setState(() => _diffWrap = !_diffWrap),
              index: currentIndex,
              total: files.length,
              onPrev: prevPath == null ? null : () => widget.onOpen(prevPath),
              onNext: nextPath == null ? null : () => widget.onOpen(nextPath),
              reviewed: _isReviewed(reviewScope, current),
              onBack: () => widget.onOpen(null),
              onPreview: current.kind == 'deleted' ? null : () => widget.onPreview(current.path),
              onReview: () => _toggleReviewed(reviewScope, current),
            ),
          );
        } else {
          final branchBase = _branch == null ? null : (base: _branch!.base, commits: _branch!.commits);
          body.add(
            _ScopeRow(
              chips: scopeChips(repo: git?.repo != false, branch: branchBase, last: last, scope: effective),
              scope: effective,
              onScope: widget.onScope,
              tail: box.maxWidth / k > 300 ? toggle : null,
              narrow: box.maxWidth / k <= 300,
            ),
          );
          if (prompt != null && timeline != null) body.add(_turnNav(timeline, prompt, last));
        }
        // 合併、變基到一半或有衝突的檔案時，範圍那一排下面接著衝突的橫幅（OperationBanner 照同樣的條件畫）。
        final banner =
            current == null &&
            effective.kind == ScopeKind.git &&
            git != null &&
            git.repo &&
            (git.operation != null || git.files.any((file) => file.kind == 'conflicted'));
        if (current == null && stale) {
          body.add(
            Padding(
              padding: EdgeInsets.fromLTRB(14 * k, 0, 14 * k, 6 * k),
              child: Row(
                spacing: 8 * k,
                children: [
                  Expanded(
                    child: Text(
                      '无法读取最新的 git 状态：${widget.git?.error}。以下为上一次读取的结果，此时不能提交、放弃更改或撤销。',
                      style: TapText.sans(11.6071, height: 17, color: c.mutedFg),
                    ),
                  ),
                  TapTextButton(label: '重试', size: 11.6071, onPressed: () => widget.git?.refresh()),
                ],
              ),
            ),
          );
        }
        if (current == null && effective.kind == ScopeKind.git && git != null && git.repo) {
          body.add(
            OperationBanner(
              status: git,
              runner: _runner,
              working: widget.working,
              agent: widget.agent,
              readOnly: stale,
            ),
          );
        }
        if (current == null && files.isNotEmpty) {
          body.add(
            _summary(
              git: git,
              effective: effective,
              files: files,
              committing: committing,
              selection: selection,
              seen: seen,
              fromGit: fromGit,
              labels: box.maxWidth / k > 380,
              afterBanner: banner,
            ),
          );
        }
        Widget content;
        if (current != null) {
          content = _diffBody(
            current,
            fromGit,
            edits,
            gitScope && current.kind == 'modified' && !stale,
            split && !narrow,
          );
        } else if (failure != null) {
          content = EmptyNote(
            '${effective.kind == ScopeKind.branch ? '无法读取分支对比' : '无法读取 git 状态'}：$failure',
            action: TapTextButton(label: '重试', size: 11.6071, onPressed: () => widget.git?.refresh()),
          );
        } else if (!ready) {
          content = EmptyNote(fromGit ? '正在读取 git 状态…' : '正在读取对话记录…');
        } else if (files.isNotEmpty) {
          content = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, file) in files.indexed) ...[
                if (index > 0) SizedBox(height: 1 * k),
                _FileRow(
                  file: file,
                  reviewed: _isReviewed(reviewScope, file),
                  committing: committing && file.git != null,
                  included: file.kind != 'conflicted' && selection.isIncluded(file.path),
                  onInclude: () => setState(() => selection.toggle(file.path)),
                  onOpen: () => widget.onOpen(file.path),
                  onReview: () => _toggleReviewed(reviewScope, file),
                  notes: _notes.list.where((comment) => comment.path == file.path).length,
                  menu: gitScope && file.git != null && git != null
                      ? (context, levels) => fileActions(
                          context,
                          levels,
                          file: file.git!,
                          status: git,
                          runner: _runner,
                          writable: !stale,
                          reviewed: _isReviewed(reviewScope, file),
                          onReview: () => _toggleReviewed(reviewScope, file),
                          onPreview: () => widget.onPreview(file.path),
                        )
                      : null,
                ),
              ],
            ],
          );
        } else if (effective.kind == ScopeKind.git) {
          content = _Clean(
            git: git,
            busy: _runner.busy,
            onPull: git == null || stale || git.operation != null || git.branch == null
                ? null
                : () => _runSync('pull', {}, GitDoing.pull),
            onPush: git == null || stale || git.operation != null || git.branch == null
                ? null
                : () => _runSync('push', {'force': false}, GitDoing.push),
          );
        } else {
          content = EmptyNote(switch (effective.kind) {
            ScopeKind.branch => '和 ${_branch?.base ?? '默认分支'} 没有差别。',
            _ when timeline == null => '读不到这个会话的对话记录。',
            ScopeKind.chat => '这段对话还没有编辑文件。',
            ScopeKind.last when last == null => '还没有提问。',
            _ => '这一轮没有编辑文件。',
          });
        }
        final bottom = widget.sheet ? MediaQuery.viewPaddingOf(context).bottom : 0.0;
        final showCommit = current == null && committing && git != null && files.isNotEmpty;
        final showRecovery =
            current == null && gitScope && git != null && (_recoveryFailure != null || _recoveryChoice != null);
        final showNotes = _notes.list.isNotEmpty;
        final scrollPadding = EdgeInsets.fromLTRB(
          8 * k,
          0,
          8 * k,
          showCommit || showRecovery || showNotes || bottom < 16 ? 16 * k : bottom,
        );
        Widget? virtualizedDiff;
        if (current != null) {
          virtualizedDiff = _tryVirtualizedDiffBody(
            current,
            fromGit,
            edits,
            gitScope && current.kind == 'modified' && !stale,
            split && !narrow,
            scrollPadding,
          );
        }
        body.add(
          Expanded(
            child:
                virtualizedDiff ??
                SingleChildScrollView(
                  controller: _scroll,
                  padding: scrollPadding,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [content, if (current == null && truncated) const EmptyNote('改动的文件太多，只列出前 400 个。')],
                  ),
                ),
          ),
        );
        if (showNotes) {
          final send = widget.onComments;
          body.add(
            NotesTray(
              comments: _notes.list,
              bottom: showCommit || showRecovery ? 0 : bottom,
              onOpen: widget.onOpen,
              onSelect: (comment) => _jumpToComment(comment, files: files, git: git, timeline: timeline),
              onDelete: _notes.remove,
              onClear: _notes.clear,
              onSend: send == null
                  ? null
                  : () {
                      if (send(commentsPrompt(_notes.list))) _notes.clear();
                    },
            ),
          );
        }
        if (showRecovery) {
          body.add(
            GitRecoveryBar(
              runner: _runner,
              failure: _recoveryFailure,
              choice: _recoveryChoice,
              bottom: showCommit ? 0 : bottom,
              onFailure: _setRecoveryFailure,
              onChoice: _setRecoveryChoice,
              onDismiss: _clearRecovery,
              onResolve: () => widget.onOpen(null),
            ),
          );
        }
        if (showCommit) {
          body.add(
            CommitArea(
              space: widget.space,
              session: widget.session,
              status: git,
              runner: _runner,
              working: widget.working,
              agent: widget.agent,
              included: selection.included,
              compose: widget.compose,
              sheet: widget.sheet,
              onResolve: () => widget.onOpen(null),
              onPushWarning: (warning) {
                _setRecoveryChoice(null);
                _setRecoveryFailure((error: warning, doing: GitDoing.push));
              },
            ),
          );
        }
        return Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (node, event) {
            if (event is! KeyDownEvent || current == null || files.length <= 1 || _noting != null) {
              return KeyEventResult.ignored;
            }
            if (FocusManager.instance.primaryFocus?.context?.widget is EditableText) {
              return KeyEventResult.ignored;
            }
            if (HardwareKeyboard.instance.isMetaPressed ||
                HardwareKeyboard.instance.isControlPressed ||
                HardwareKeyboard.instance.isAltPressed) {
              return KeyEventResult.ignored;
            }
            if (event.logicalKey == LogicalKeyboardKey.bracketLeft && prevPath != null) {
              widget.onOpen(prevPath);
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.bracketRight && nextPath != null) {
              widget.onOpen(nextPath);
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: DefaultTextStyle.merge(
            style: TextStyle(color: c.fg),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: body),
          ),
        );
      },
    );
  }

  /// 乾淨工作區的快捷拉取／推送：結果與失敗統一收斂到持久恢復條。
  Future<void> _runSync(String action, Map<String, Object?> body, GitDoing doing) async {
    _clearRecovery();
    try {
      final done = await _runner.run(action, body, action);
      if (!mounted) return;
      if (done.choice != null) {
        _setRecoveryChoice(done.choice);
        return;
      }
      showGitNotice(context, done.message);
    } catch (error) {
      if (mounted) _setRecoveryFailure((error: error, doing: doing));
    }
  }

  /// 欄寬不足 600px 時以寬浮層展開左右對照 Diff。
  void _openSplitSheet(_Row current, bool fromGit, List<ChatEdit> edits) {
    final size = MediaQuery.sizeOf(context);
    final k = cssPx(context);
    final hunks = fromGit
        ? (_diff == null ? const <Hunk>[] : _parseDiff(_diff!.text).hunks)
        : (edits.where((e) => e.path == current.path).firstOrNull?.hunks ?? const <Hunk>[]);
    final truncated = fromGit
        ? (_diff?.truncated ?? false)
        : (edits.where((e) => e.path == current.path).firstOrNull?.truncated ?? false);
    final estimated = DiffView.estimateItemCount(hunks, split: true, truncated: truncated);
    showSheet<void>(
      context,
      title: current.path,
      wide: true,
      width: math.min(1180.0, size.width / k - 32),
      height: size.height / k - 48,
      builder: (context) {
        final pad = EdgeInsets.all(14 * cssPx(context));
        if (hunks.isEmpty) return Padding(padding: pad, child: const EmptyNote('没有文字改动。'));
        final view = DiffView(hunks: hunks, truncated: truncated, split: true);
        if (estimated > DiffView.virtualizeThreshold) {
          return view.buildVirtualizedScrollView(context, padding: pad);
        }
        return SingleChildScrollView(padding: pad, child: view);
      },
    );
  }

  /// 點擊評論托盤項目：跨範圍切換（若檔案不在目前範圍）並捲動錨定到該條評論。
  void _jumpToComment(
    DiffComment comment, {
    required List<_Row> files,
    required GitStatus? git,
    required Timeline? timeline,
  }) {
    _pendingCommentId = comment.id;
    if (files.any((file) => file.path == comment.path)) {
      if (widget.open == comment.path) {
        _scrollToPendingComment();
      } else {
        widget.onOpen(comment.path);
      }
      return;
    }
    ChangeScope? target;
    if (git?.repo == true && git!.files.any((file) => file.path == comment.path)) {
      target = ChangeScope.git;
    } else if (_branch?.files.any((file) => file.path == comment.path) == true) {
      target = ChangeScope.branch;
    } else if (timeline != null && transcriptEdits(timeline).any((edit) => edit.path == comment.path)) {
      target = ChangeScope.chat;
    }
    if (target != null) {
      if (widget.onOpenInScope case final openInScope?) {
        openInScope(target, comment.path);
      } else {
        widget.onScope(target);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.onOpen(comment.path);
        });
      }
    } else {
      widget.onOpen(comment.path);
    }
  }

  void _scrollToPendingComment({int? estimatedRowIndex}) {
    final id = _pendingCommentId;
    if (id == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pendingCommentId != id) return;
      final ctx = _commentKeys[id]?.currentContext;
      if (ctx != null) {
        _pendingCommentId = null;
        Scrollable.ensureVisible(ctx, alignment: 0.35, duration: const Duration(milliseconds: 220), curve: tapEase);
        return;
      }
      if (estimatedRowIndex != null && _scroll.hasClients) {
        final target = (estimatedRowIndex * 18.0).clamp(0.0, _scroll.position.maxScrollExtent);
        _scroll.jumpTo(target);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _pendingCommentId != id) return;
          final mountedCtx = _commentKeys[id]?.currentContext;
          if (mountedCtx != null) {
            _pendingCommentId = null;
            Scrollable.ensureVisible(
              mountedCtx,
              alignment: 0.35,
              duration: const Duration(milliseconds: 220),
              curve: tapEase,
            );
          }
        });
      }
    });
  }

  /// 看著某一輪時下面那一列：前後翻到改過檔案的那幾輪，寫倒數第幾輪（跟交付卡同一個算法）。
  Widget _turnNav(Timeline timeline, String prompt, String? last) {
    final rounds = roundPrompts(timeline.items);
    final prompts = {for (final item in timeline.items) item.key: item};
    String textOf(Item? item) => switch (item) {
      UserItem(:final text) => text,
      CommandItem(:final name, :final args) => args == null || args.isEmpty ? name : '$name $args',
      _ => '',
    }.replaceAll(RegExp(r'\s+'), ' ').trim();
    final turns = [
      for (final item in timeline.items)
        if (item is TurnItem && item.prompt != null && ((item.added ?? 0) != 0 || (item.removed ?? 0) != 0))
          (
            prompt: item.prompt!,
            at: prompts[item.prompt]?.at ?? item.at,
            text: textOf(prompts[item.prompt]),
            added: item.added ?? 0,
            removed: item.removed ?? 0,
          ),
    ];
    final edited = {for (final turn in turns) turn.prompt};
    final steps = turnSteps(rounds, edited, last, prompt);
    final asked = prompts[prompt];
    String roundName(String key) {
      final position = rounds.indexOf(key);
      return key == last
          ? '最新一轮'
          : position < 0
          ? '这一轮'
          : '倒数第 ${rounds.length - position} 轮';
    }

    // 點中間那一段：列出改過檔案的每一輪（最後一輪沒改也列著），新的在上面。
    final menu = [
      if (last != null && !edited.contains(last)) (prompt: last, at: null, text: '', hint: null),
      for (final turn in turns.reversed)
        (
          prompt: turn.prompt,
          at: turn.at,
          text: turn.text,
          hint: turn.added != 0 || turn.removed != 0 ? '+${turn.added} −${turn.removed}' : null,
        ),
    ];
    return _TurnNav(
      steps: steps,
      when: clockOf(asked?.at),
      text: textOf(asked),
      onScope: widget.onScope,
      menu: [
        for (final turn in menu)
          (
            label:
                '${roundName(turn.prompt)}${turn.at != null ? ' · ${clockOf(turn.at)}' : ''}${turn.text.isNotEmpty ? ' ${turn.text.length > 18 ? '${turn.text.substring(0, 18)}…' : turn.text}' : ''}',
            hint: turn.hint,
            run: () => widget.onScope(turn.prompt == last ? ChangeScope.last : ChangeScope.turn(turn.prompt)),
          ),
      ],
    );
  }

  Widget _summary({
    required GitStatus? git,
    required ChangeScope effective,
    required List<_Row> files,
    required bool committing,
    required CommitSelection selection,
    required int seen,
    required bool fromGit,
    required bool labels,
    required bool afterBanner,
  }) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final style = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    final sum = totals([
      for (final file in files) GitFile(path: file.path, kind: '', added: file.added, removed: file.removed),
    ]);
    final branch = git?.branch;
    final children = <Widget>[
      if (committing)
        SizedBox(
          width: touch ? 30 : 24 * k,
          height: 28 * k,
          child: OverflowBox(
            maxWidth: touch ? 40 : 28 * k,
            maxHeight: touch ? 36 : 28 * k,
            alignment: touch ? const Alignment(-0.2, 0) : Alignment.centerLeft,
            child: IncludeBox(
              state: selection.state,
              summary: true,
              label: selection.state == true ? '全部不提交' : '全部提交',
              onToggle: () => setState(() => selection.setAll(selection.state != true)),
            ),
          ),
        ),
      if (effective.kind == ScopeKind.git && branch != null)
        Flexible(
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 2.5 * 11.1429),
            child: Text(
              '$branch${git!.ahead > 0 ? ' ↑${git.ahead}' : ''}${git.behind > 0 ? ' ↓${git.behind}' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.mono(11.1429, height: 16.7143, color: c.fg2),
            ),
          ),
        ),
      if (effective.kind == ScopeKind.branch && _branch != null) Text('${_branch!.commits} 个提交', style: style),
      Text('${files.length} 个文件', style: style),
      if (sum.added > 0 || sum.removed > 0) ChangeStat(added: sum.added, removed: sum.removed),
      if (seen > 0) Text('已看 $seen', style: style),
    ];
    // 這一列的高（`.changes-summary`，接在範圍或前後翻那一列下面，上面不留、下面留 8）：只有字時是一行字（12×縮放、行高 1.5，
    // 網頁端 16.7、電腦 18）——上一轮、这段对话、某一轮；「未提交」前面全選的勾 28 高（觸控 36，上下各伸出 4）撐成 28；git 的
    // 範圍沒有勾時（对比分支、合併到一半）照右邊的交叉审查與重新读取（上下各伸出 4：28 的按鈕佔 20，觸控的交叉审查 36 佔 28）。
    // 对比分支手機高 36、電腦高 28（內容 28、20 加下面 8），不強制撐高沒有核取框的範圍列。
    final line = committing
        ? 28 * k
        : fromGit
        ? (touch ? 28.0 : 20 * k)
        : 16.7143;
    // 上面接著衝突的橫幅（不是緊接在範圍那一排下面）時，網頁端 `.changes-summary` 上面照樣留 8（`.insp :is(.changes-bar,
    // .changes-turns) + .changes-summary` 才不留）：合併到一半時手機 44、電腦 36 高。
    return Padding(
      padding: EdgeInsets.fromLTRB(committing ? 6 * k : 14 * k, afterBanner ? 8 * k : 0, 14 * k, 8 * k),
      child: SizedBox(
        height: line,
        child: Row(
          children: [
            // 左邊一組放不下時先把分支名稱收成省略號（Flexible 跟 Spacer 並排會各分一半剩下的寬度，所以另包一層）。
            Expanded(
              child: Row(
                children: [
                  for (final (index, child) in children.indexed) ...[if (index > 0) SizedBox(width: 8 * k), child],
                ],
              ),
            ),
            // 交叉審查與重新讀取：git 的範圍才有，靠右（頂上那一排留給範圍）；欄窄時交叉審查只留圖示。按鈕比這一列高，上下
            // 伸出去（`.changes-actions` 的上下 −4），不撐高這一列。
            if (fromGit)
              Transform.translate(
                offset: Offset(6 * k, 0),
                child: OverflowBox(
                  fit: OverflowBoxFit.deferToChild,
                  maxHeight: touch ? 36 : 28 * k,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // `.changes-review`：左右內距 6、圖示 14、間隔 4（CSS 像素）；只留圖示時名稱照舊是「交叉审查」
                      // （網頁端的 aria-label）。
                      Semantics(
                        container: true,
                        button: true,
                        label: '交叉审查',
                        onTap: _review,
                        excludeSemantics: true,
                        child: TapTextButton(
                          label: labels ? '交叉审查' : '',
                          icon: TapIcon.scanSearch,
                          iconSize: 14 * k,
                          gap: 4 * k,
                          padding: 6 * k,
                          size: 11.6071,
                          height: touch ? 36 : 28 * k,
                          onPressed: _review,
                        ),
                      ),
                      SizedBox(width: 2 * k),
                      TouchHitPad(
                        enabled: touch,
                        minWidth: 36,
                        minHeight: 36,
                        child: InspIconButton(
                          icon: TapIcon.rotateCw,
                          label: '重新读取',
                          small: true,
                          size: 14,
                          busy: widget.git?.loading ?? false,
                          onTap: () => widget.git?.refresh(),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 「交叉审查」：請另一個 CLI 唯讀地審查這些改動，意見變成行內評論（review_sheet.dart）。
  void _review() {
    final session = latestOf(widget.space.sessions, widget.session);
    if (session != null) showReviewSheet(context, space: widget.space, session: session);
  }

  Widget _diffBody(_Row current, bool fromGit, List<ChatEdit> edits, bool revertable, bool split) {
    final k = cssPx(context);
    final c = TapTheme.colorsOf(context);
    final path = current.path;
    // 點行號寫評論，評論掛在那一行下面；對不上原本那一行的列在 diff 下面。
    Widget show(List<Hunk> hunks, bool truncated) {
      final rows = [for (final (index, hunk) in hunks.indexed) ...hunkRows(hunk, index)];
      final byKey = {for (final row in rows) row.key: row};
      final (:placed, :loose) = anchorComments(rows, [
        for (final comment in _notes.list)
          if (comment.path == path) comment,
      ]);
      final target = _noting?.path == path ? _noting : null;
      _NoteTarget at(DiffRow row, [DiffComment? comment]) => (
        key: row.key,
        path: path,
        line: row.number,
        removed: row.sign == '-',
        code: row.code,
        id: comment?.id,
        note: comment?.note ?? '',
      );
      Widget editor(_NoteTarget target, {VoidCallback? reference, bool loose = false}) => NoteEditor(
        key: ValueKey('editor-${target.key}'),
        initial: target.note,
        editing: target.id != null,
        loose: loose,
        autofocus: _notingAutofocus,
        onChanged: (text) => _updateDraft(target, text),
        onCancel: () {
          _clearDraft(target.path);
          setState(() => _noting = null);
        },
        onSave: (note) {
          _clearDraft(target.path);
          _noting = null;
          _notes.put((
            id: target.id,
            path: target.path,
            line: target.line,
            removed: target.removed,
            code: target.code,
            note: note,
            by: null,
          ));
          if (mounted) setState(() {});
        },
        onReference: reference,
      );
      Widget card(DiffComment comment, [DiffRow? row]) => target?.id == comment.id
          ? editor(target!, loose: row == null)
          : NoteCard(
              key: _commentKey(comment.id),
              comment: comment,
              where: row == null,
              loose: row == null,
              onEdit: () => setState(() {
                _notingAutofocus = true;
                _noting = row != null
                    ? at(row, comment)
                    : (
                        key: 'loose:${comment.id}',
                        path: comment.path,
                        line: comment.line,
                        removed: comment.removed,
                        code: comment.code,
                        id: comment.id,
                        note: comment.note,
                      );
              }),
              onDelete: () => _notes.remove(comment.id),
            );
      final below = <String, List<Widget>>{
        for (final MapEntry(:key, :value) in placed.entries)
          key: [for (final comment in value) card(comment, byKey[key])],
      };
      // 正在寫的新評論跟著那一行（diff 重新讀過、行移了也一樣）；那一行不在了就放到下面。
      Widget? stray;
      if (target != null && target.id == null) {
        final reference = widget.onReference;
        Widget fresh({bool loose = false}) => editor(
          target,
          loose: loose,
          reference: reference == null
              ? null
              : () {
                  reference(lineLabel(path, target.line, target.removed));
                  _clearDraft(path);
                  setState(() => _noting = null);
                  if (widget.sheet || UiScale.mobileOf(context)) {
                    showToast(
                      context,
                      '已引用第 ${target.line} 行',
                      note: splitPath(path).name,
                      duration: const Duration(seconds: 2),
                      success: true,
                    );
                  }
                },
        );
        final spot =
            rows
                .where(
                  (row) => (row.sign == '-') == target.removed && row.number == target.line && row.code == target.code,
                )
                .firstOrNull
                ?.key ??
            (byKey[target.key]?.code == target.code ? target.key : null);
        if (spot != null) {
          (below[spot] ??= []).add(fresh());
        } else {
          stray = fresh(loose: true);
        }
      }
      if (_pendingCommentId != null &&
          _notes.list.any((comment) => comment.id == _pendingCommentId && comment.path == path)) {
        _scrollToPendingComment();
      }
      return Padding(
        padding: EdgeInsets.only(top: 8 * k),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _diffOf(current, hunks, truncated, revertable, split, below, (row) {
              setState(() {
                _notingAutofocus = true;
                _noting = at(row, placed[row.key]?.firstOrNull);
              });
            }),
            if (loose.isNotEmpty || stray != null) ...[
              SizedBox(height: 12 * k),
              Text(
                loose.isNotEmpty ? '这几条评论原来的那一行已经变了：' : '要评论的那一行已经变了：',
                style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
              ),
              for (final comment in loose) ...[SizedBox(height: 6 * k), card(comment)],
              if (stray != null) ...[SizedBox(height: 6 * k), stray],
            ],
          ],
        ),
      );
    }

    if (!fromGit) {
      final edit = edits.where((file) => file.path == current.path).firstOrNull;
      return edit != null && edit.hunks.isNotEmpty
          ? show(edit.hunks, edit.truncated)
          : const EmptyNote('对话记录里没有这次编辑的 diff。');
    }
    if (_diffError != null) return EmptyNote('读不到 diff：$_diffError');
    final diff = _diff;
    if (diff == null) return const EmptyNote('正在读取 diff…');
    final parsed = _parseDiff(diff.text);
    if (parsed.binary || current.binary) return const EmptyNote('二进制文件，没有文字 diff。');
    if (parsed.hunks.isEmpty) return const EmptyNote('没有文字改动（可能只改了权限）。');
    return show(parsed.hunks, diff.truncated);
  }

  /// 大型檔案 Diff（超過 [DiffView.virtualizeThreshold] 列）改以虛擬化 [ListView.builder] 呈現；短小 Diff 維持既有單一卡片容器。
  Widget? _tryVirtualizedDiffBody(
    _Row current,
    bool fromGit,
    List<ChatEdit> edits,
    bool revertable,
    bool split,
    EdgeInsets scrollPadding,
  ) {
    if (!_diffWrap) return null;
    final List<Hunk> hunks;
    final bool truncated;
    if (!fromGit) {
      final edit = edits.where((file) => file.path == current.path).firstOrNull;
      if (edit == null || edit.hunks.isEmpty) return null;
      hunks = edit.hunks;
      truncated = edit.truncated;
    } else {
      if (_diffError != null || _diff == null) return null;
      final parsed = _parseDiff(_diff!.text);
      if (parsed.binary || current.binary || parsed.hunks.isEmpty) return null;
      hunks = parsed.hunks;
      truncated = _diff!.truncated;
    }
    final estimated = DiffView.estimateItemCount(hunks, split: split, hasHunkBar: revertable, truncated: truncated);
    if (estimated <= DiffView.virtualizeThreshold) return null;

    final k = cssPx(context);
    final c = TapTheme.colorsOf(context);
    final path = current.path;
    final rows = [for (final (index, hunk) in hunks.indexed) ...hunkRows(hunk, index)];
    final byKey = {for (final row in rows) row.key: row};
    final (:placed, :loose) = anchorComments(rows, [
      for (final comment in _notes.list)
        if (comment.path == path) comment,
    ]);
    final target = _noting?.path == path ? _noting : null;
    _NoteTarget at(DiffRow row, [DiffComment? comment]) => (
      key: row.key,
      path: path,
      line: row.number,
      removed: row.sign == '-',
      code: row.code,
      id: comment?.id,
      note: comment?.note ?? '',
    );
    Widget editor(_NoteTarget target, {VoidCallback? reference, bool loose = false}) => NoteEditor(
      key: ValueKey('editor-${target.key}'),
      initial: target.note,
      editing: target.id != null,
      loose: loose,
      autofocus: _notingAutofocus,
      onChanged: (text) => _updateDraft(target, text),
      onCancel: () {
        _clearDraft(target.path);
        setState(() => _noting = null);
      },
      onSave: (note) {
        _clearDraft(target.path);
        _noting = null;
        _notes.put((
          id: target.id,
          path: target.path,
          line: target.line,
          removed: target.removed,
          code: target.code,
          note: note,
          by: null,
        ));
        if (mounted) setState(() {});
      },
      onReference: reference,
    );
    Widget card(DiffComment comment, [DiffRow? row]) => target?.id == comment.id
        ? editor(target!, loose: row == null)
        : NoteCard(
            key: _commentKey(comment.id),
            comment: comment,
            where: row == null,
            loose: row == null,
            onEdit: () => setState(() {
              _notingAutofocus = true;
              _noting = row != null
                  ? at(row, comment)
                  : (
                      key: 'loose:${comment.id}',
                      path: comment.path,
                      line: comment.line,
                      removed: comment.removed,
                      code: comment.code,
                      id: comment.id,
                      note: comment.note,
                    );
            }),
            onDelete: () => _notes.remove(comment.id),
          );
    final below = <String, List<Widget>>{
      for (final MapEntry(:key, :value) in placed.entries)
        key: [for (final comment in value) card(comment, byKey[key])],
    };
    Widget? stray;
    if (target != null && target.id == null) {
      final reference = widget.onReference;
      Widget fresh({bool loose = false}) => editor(
        target,
        loose: loose,
        reference: reference == null
            ? null
            : () {
                reference(lineLabel(path, target.line, target.removed));
                _clearDraft(path);
                setState(() => _noting = null);
                if (widget.sheet || UiScale.mobileOf(context)) {
                  showToast(
                    context,
                    '已引用第 ${target.line} 行',
                    note: splitPath(path).name,
                    duration: const Duration(seconds: 2),
                    success: true,
                  );
                }
              },
      );
      final spot =
          rows
              .where(
                (row) => (row.sign == '-') == target.removed && row.number == target.line && row.code == target.code,
              )
              .firstOrNull
              ?.key ??
          (byKey[target.key]?.code == target.code ? target.key : null);
      if (spot != null) {
        (below[spot] ??= []).add(fresh());
      } else {
        stray = fresh(loose: true);
      }
    }
    if (_pendingCommentId != null &&
        _notes.list.any((comment) => comment.id == _pendingCommentId && comment.path == path)) {
      int? rowIdx;
      for (final MapEntry(key: rowKey, value: list) in placed.entries) {
        if (list.any((comment) => comment.id == _pendingCommentId)) {
          rowIdx = rows.indexWhere((r) => r.key == rowKey);
          break;
        }
      }
      _scrollToPendingComment(estimatedRowIndex: rowIdx != null && rowIdx >= 0 ? rowIdx : rows.length);
    }
    final diffWidget = _diffOf(current, hunks, truncated, revertable, split, below, (row) {
      setState(() {
        _notingAutofocus = true;
        _noting = at(row, placed[row.key]?.firstOrNull);
      });
    });
    final trailing = <Widget>[
      if (loose.isNotEmpty || stray != null) ...[
        SizedBox(height: 12 * k),
        Text(
          loose.isNotEmpty ? '这几条评论原来的那一行已经变了：' : '要评论的那一行已经变了：',
          style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
        ),
        for (final comment in loose) ...[SizedBox(height: 6 * k), card(comment)],
        if (stray != null) ...[SizedBox(height: 6 * k), stray],
      ],
    ];
    return diffWidget.buildVirtualizedScrollView(
      context,
      controller: _scroll,
      padding: scrollPadding.copyWith(top: scrollPadding.top + 8 * k),
      trailing: trailing,
    );
  }

  DiffView _diffOf(
    _Row current,
    List<Hunk> hunks,
    bool truncated,
    bool revertable,
    bool split,
    Map<String, List<Widget>> below,
    ValueChanged<DiffRow> onLine,
  ) {
    return DiffView(
      hunks: hunks,
      truncated: truncated,
      split: split,
      wrap: _diffWrap,
      lineTitle: '评论这一行',
      below: below,
      onLine: onLine,
      hunkBar: revertable
          ? (hunk, index) => HunkBar(
              key: ValueKey('$index:${hunk.newStart}:${hunk.lines.length}'),
              start: hunk.newStart,
              working: widget.working,
              agent: agentName(widget.agent),
              onRevert: () async {
                try {
                  await _runner.run('revertHunk', {
                    'path': current.path,
                    'oldStart': hunk.oldStart,
                    'oldLines': hunk.oldLines,
                    'newStart': hunk.newStart,
                    'newLines': hunk.newLines,
                    'lines': hunk.lines,
                  }, '撤销这段');
                  return null;
                } catch (error) {
                  return '$error';
                }
              },
            )
          : null,
    );
  }
}

/// 「改动」頂上那一排（`.changes-bar` 裡的 `.settings-seg.changes-scopes`）：每一格一樣寬，看著的浮起來；最右邊是電腦上
/// 左右對照的開關。手機上每一格 32 高、這一排左邊留 14；電腦上 26 高、左邊留 12。
class _ScopeRow extends StatelessWidget {
  const _ScopeRow({required this.chips, required this.scope, required this.onScope, this.tail, this.narrow = false});

  final List<ScopeChip> chips;
  final ChangeScope scope;
  final ValueChanged<ChangeScope> onScope;
  final Widget? tail;

  /// 右側欄拖得很窄（300 以下）：兩邊與每一格的留白少一點。
  final bool narrow;

  /// 一格：看著的浮起來（頁面底色、淡淡的陰影、500；深色時是 --border-strong）。
  Widget _cell(
    BuildContext context,
    TapColors c,
    double k,
    bool touch,
    bool dark,
    ScopeChip chip,
    bool selected,
    PartStyle part,
  ) {
    final color = selected ? (dark ? c.borderStrong : c.panelBg) : null;
    final radius = BorderRadius.circular(TapSizes.radiusSm * k);
    final shadows = selected
        ? dark
              ? [BoxShadow(color: const Color(0x66000000), offset: Offset(0, 1 * k), blurRadius: 2 * k)]
              : [
                  BoxShadow(color: const Color(0x1f141413), offset: Offset(0, 1 * k), blurRadius: 2 * k),
                  BoxShadow(color: const Color(0x0d141413), offset: Offset(0, 1 * k), blurRadius: 1 * k),
                ]
        : null;
    return AnimatedContainer(
      duration: TapMotion.fast,
      height: (touch ? 32 : 26) * k,
      padding: EdgeInsets.symmetric(horizontal: (narrow ? 3 : 6) * k),
      alignment: Alignment.center,
      decoration: part.isEmpty
          ? BoxDecoration(color: color, borderRadius: radius, boxShadow: shadows)
          : PartSurface(
              part,
              color: color ?? const Color(0x00000000),
              radius: radius,
              shadows: shadows,
              current: c.fg,
              scale: k,
            ).decoration(context),
      child: Text(
        PartText.text(part, chip.label),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: PartText.style(
          part,
          TapText.sans(
            11.1429,
            height: 16.7143,
            weight: selected ? FontWeight.w500 : FontWeight.w400,
            color: selected ? c.fg : c.fg2,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final dark = TapTheme.of(context).dark;
    final active = chipOf(scope);
    return Container(
      constraints: BoxConstraints(minHeight: 44 * k),
      padding: EdgeInsets.fromLTRB((narrow ? 8 : (touch ? 14 : 12)) * k, 0, (narrow ? 6 : 8) * k, 0),
      child: Row(
        children: [
          Expanded(
            // 一組 radio（`.settings-seg` 的 `input[type=radio]`）：Tab 只停選中的那一段，方向鍵換、焦點跟著，外框畫在那一段
            // 外面離 1（`.settings-seg label:has(input:focus-visible)`）。
            child: RadioKeys(
              count: chips.length,
              selected: chips.indexWhere((chip) => chip.id == active),
              onSelect: (index) => _pick(chips[index]),
              child: Semantics(
                label: '要看的改动',
                explicitChildNodes: true,
                child: Container(
                  padding: EdgeInsets.all(2 * k),
                  decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
                  child: Row(
                    children: [
                      for (final (index, chip) in chips.indexed) ...[
                        if (index > 0) SizedBox(width: 2 * k),
                        Expanded(
                          child: FocusTap(
                            onTap: () => _pick(chip),
                            traverse: chip.id == active,
                            radius: TapSizes.radiusSm * k,
                            unit: k,
                            ring: const RingStyle(offset: 1),
                            child: Semantics(
                              container: true,
                              inMutuallyExclusiveGroup: true,
                              checked: chip.id == active,
                              label: chip.label,
                              hint: chip.title,
                              onTap: () => _pick(chip),
                              excludeSemantics: true,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => _pick(chip),
                                // 主題的掛勾樣式（`[data-part="segment"]`，看著的是 selected）：底、圓角、陰影、字。
                                child: ThemePart(
                                  part: 'segment',
                                  states: {if (chip.id == active) 'selected'},
                                  effects: false,
                                  builder: (context, part) =>
                                      _cell(context, c, k, touch, dark, chip, chip.id == active, part),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (tail != null) ...[SizedBox(width: 6 * k), tail!],
        ],
      ),
    );
  }

  /// 看著更早的某一輪時再點「上一轮」：回到最後一輪。
  void _pick(ScopeChip chip) {
    if (chip.id == ScopeChipId.turn && scope.kind == ScopeKind.turn) {
      onScope(ChangeScope.last);
    } else if (chip.id != chipOf(scope)) {
      onScope(chip.scope);
    }
  }
}

/// 「上一轮」下面那一列（`.changes-turns`）：‹ 最新一轮 · 06:32 登录后… ›，點中間列出每一輪。
class _TurnNav extends StatefulWidget {
  const _TurnNav({
    required this.steps,
    required this.when,
    required this.text,
    required this.onScope,
    required this.menu,
  });

  final TurnSteps steps;
  final String when;
  final String text;
  final ValueChanged<ChangeScope> onScope;
  final List<({String label, String? hint, VoidCallback run})> menu;

  @override
  State<_TurnNav> createState() => _TurnNavState();
}

class _TurnNavState extends State<_TurnNav> {
  final _middle = GlobalKey();

  void _pick() {
    final anchor = _middle.currentContext;
    if (anchor == null) return;
    final rect = context_menu.overlayRect(anchor);
    context_menu.showContextMenu(
      context,
      x: rect.left,
      y: rect.bottom + 4,
      dropdown: true,
      items: [
        for (final (index, item) in widget.menu.indexed)
          context_menu.MenuEntry(
            id: 'turn-$index',
            label: item.hint == null ? item.label : '${item.label}  ${item.hint}',
            icon: TapIcon.fileDiff,
            run: item.run,
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final steps = widget.steps;
    final label = steps.latest
        ? '最新一轮'
        : steps.fromEnd != null
        ? '倒数第 ${steps.fromEnd} 轮'
        : '这一轮';
    final side = touch ? 36.0 : 26 * k;
    return Padding(
      padding: EdgeInsets.fromLTRB((touch ? 6 : 8) * k, 0, (touch ? 6 : 8) * k, 4 * k),
      child: Semantics(
        label: '切换轮次',
        explicitChildNodes: true,
        child: Row(
          children: [
            InspIconButton(
              icon: TapIcon.chevronLeft,
              label: '往前一轮',
              small: true,
              width: side / k,
              height: side / k,
              onTap: steps.prev == null ? null : () => widget.onScope(ChangeScope.turn(steps.prev!)),
            ),
            SizedBox(width: 2 * k),
            Expanded(
              child: FocusTap(
                onTap: _pick,
                radius: TapSizes.radiusSm * 7 / 8 * k,
                unit: k,
                child: Semantics(
                  container: true,
                  button: true,
                  label: widget.text.isEmpty ? label : '$label：${widget.text}',
                  onTap: _pick,
                  excludeSemantics: true,
                  child: GestureDetector(
                    key: _middle,
                    behavior: HitTestBehavior.opaque,
                    onTap: _pick,
                    child: Container(
                      height: touch ? 36 : 28 * k,
                      padding: EdgeInsets.symmetric(horizontal: 8 * k),
                      child: Row(
                        children: [
                          Text(
                            label,
                            style: TapText.sans(11.1429, height: 16.7, weight: FontWeight.w500, color: c.fg),
                          ),
                          if (widget.when.isNotEmpty) ...[
                            SizedBox(width: 6 * k),
                            Text(widget.when, style: TapText.sans(11.1429, height: 16.7, color: c.mutedFg)),
                          ],
                          if (widget.text.isNotEmpty) ...[
                            SizedBox(width: 6 * k),
                            Flexible(
                              child: Text(
                                widget.text,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(11.1429, height: 16.7, color: c.mutedFg),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            SizedBox(width: 2 * k),
            InspIconButton(
              icon: TapIcon.chevronRight,
              label: '往后一轮',
              small: true,
              width: side / k,
              height: side / k,
              onTap: steps.next == null
                  ? null
                  : () => widget.onScope(steps.next == lastTurn ? ChangeScope.last : ChangeScope.turn(steps.next!)),
            ),
          ],
        ),
      ),
    );
  }
}

/// 看 diff 時的標題列（`.changes-head`）：手機上只寫所在的目錄（檔名在面板標題列），電腦上是返回、檔名與目錄。右邊是增刪
/// 行數、上/下檔案翻檔（`‹ 2/6 ›`）、折行／橫向捲動切換、（電腦）左右對照、查看整個文件、「已看」。
class _FileHead extends StatelessWidget {
  const _FileHead({
    required this.file,
    required this.sheet,
    required this.reviewed,
    required this.onBack,
    required this.onPreview,
    required this.onReview,
    required this.wrap,
    required this.onToggleWrap,
    this.index = -1,
    this.total = 0,
    this.onPrev,
    this.onNext,
    this.toggle,
  });

  final _Row file;
  final bool sheet;
  final bool reviewed;
  final VoidCallback onBack;
  final VoidCallback? onPreview;
  final VoidCallback onReview;
  final bool wrap;
  final VoidCallback onToggleWrap;
  final int index;
  final int total;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;
  final Widget? toggle;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final parts = splitPath(file.path);
    final gap = (sheet ? 4 : 6) * k;
    return Container(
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
            InspIconButton(icon: TapIcon.arrowLeft, label: '回到文件列表', small: true, size: 16, onTap: onBack),
            SizedBox(width: 6 * k),
          ],
          Expanded(
            child: sheet
                ? Text(
                    parts.dir.isEmpty ? '根目录' : parts.dir,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.mono(10.2143, height: 11, color: c.mutedFg),
                  )
                : FileLabel(path: file.path),
          ),
          SizedBox(width: gap),
          ChangeStat(added: file.added, removed: file.removed),
          if (total > 1 && index >= 0) ...[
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
                    onTap: onPrev,
                  ),
                ),
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: 2 * k),
                  child: Text(
                    '${index + 1}/$total',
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
                    onTap: onNext,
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
              icon: wrap ? TapIcon.arrowLeftRight : TapIcon.cornerDownLeft,
              label: wrap ? '切换为横向滚动' : '切换为自动折行',
              small: true,
              size: 14,
              on: !wrap,
              onTap: onToggleWrap,
            ),
          ),
          if (toggle != null) ...[SizedBox(width: gap), toggle!],
          if (onPreview != null) ...[
            SizedBox(width: gap),
            TouchHitPad(
              enabled: touch,
              minWidth: 36,
              minHeight: 36,
              child: InspIconButton(icon: TapIcon.eye, label: '查看整个文件', small: true, onTap: onPreview),
            ),
          ],
          SizedBox(width: gap),
          ReviewBox(checked: reviewed, label: '已看', text: sheet && total > 1 ? null : '已看', onToggle: onReview),
        ],
      ),
    );
  }
}

/// 清單的一列（`.changes-list li`）：git 範圍提交時左邊是要不要提交的勾選；整列可點看 diff；右邊是「⋯」（git 範圍）或
/// 「已看」。已看的一列淡一半，衝突的檔名是紅的；滑鼠移上去整列一起亮。
class _FileRow extends StatefulWidget {
  const _FileRow({
    required this.file,
    required this.reviewed,
    required this.committing,
    required this.included,
    required this.onInclude,
    required this.onOpen,
    required this.onReview,
    required this.menu,
    this.notes = 0,
  });

  /// 這個檔案攢著幾條評論。
  final int notes;
  final _Row file;
  final bool reviewed;
  final bool committing;
  final bool included;
  final VoidCallback onInclude;
  final VoidCallback onOpen;
  final VoidCallback onReview;

  /// 「⋯」裡的項目（git 範圍才有）。
  final List<Widget> Function(BuildContext context, DropLevels levels)? menu;

  @override
  State<_FileRow> createState() => _FileRowState();
}

class _FileRowState extends State<_FileRow> {
  var _over = false;
  var _down = false;
  final _menu = DropMenuHandle();
  final _rowKey = GlobalKey();

  /// 長按：選單在這一列的左下（左邊往右 24、底邊往上 2，網頁端的寫法）。
  void _hold() {
    final box = _rowKey.currentContext?.findRenderObject();
    if (box is! RenderBox) return;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    _menu.open(Offset(rect.left + 24, rect.bottom - 2));
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final file = widget.file;
    final parts = splitPath(file.path);
    final conflicted = file.kind == 'conflicted';
    final menu = widget.menu;
    final row = FocusTap(
      onTap: widget.onOpen,
      radius: TapSizes.radiusSm * 7 / 8 * k,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        label: [
          parts.name,
          if (parts.dir.isNotEmpty) parts.dir,
          if (widget.notes > 0) '${widget.notes} 条评论',
          if (file.kind == 'untracked' && file.added == 0)
            '新文件'
          else if (file.binary)
            '二进制'
          else ...[
            if (file.added > 0) '+${file.added}',
            if (file.removed > 0) '−${file.removed}',
          ],
        ].join(' '),
        onTap: widget.onOpen,
        excludeSemantics: true,
        child: context_menu.BrowserContextMenuGuard(
          enabled: menu != null,
          child: GestureDetector(
            key: _rowKey,
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _down = true),
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.onOpen,
            // git 範圍的檔案：長按、右鍵打開跟「⋯」同一個選單。
            onLongPress: menu == null ? null : _hold,
            onSecondaryTapUp: menu == null ? null : (details) => _menu.open(details.globalPosition),
            child: Opacity(
              opacity: widget.reviewed ? 0.5 : 1,
              child: Container(
                constraints: BoxConstraints(minHeight: 36 * k),
                padding: EdgeInsets.fromLTRB((widget.committing ? 2 : 8) * k, 5 * k, 8 * k, 5 * k),
                child: Row(
                  children: [
                    ChangeKindMark(file.kind ?? 'modified'),
                    SizedBox(width: 10 * k),
                    Expanded(
                      child: FileLabel(path: file.path, color: conflicted ? c.destructive : null),
                    ),
                    SizedBox(width: 10 * k),
                    if (widget.notes > 0) ...[
                      TapIconView(TapIcon.messageSquare, size: 12 * k, color: c.brand),
                      SizedBox(width: 3 * k),
                      Text(
                        '${widget.notes}',
                        style: TapText.sans(
                          10.6786,
                          height: 16,
                          color: c.brand,
                        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                      ),
                      SizedBox(width: 10 * k),
                    ],
                    if (file.kind == 'untracked' && file.added == 0)
                      Text('新文件', style: TapText.sans(10.6786, height: 16, color: c.mutedFg))
                    else if (file.binary)
                      Text('二进制', style: TapText.sans(10.6786, height: 16, color: c.mutedFg))
                    else
                      ChangeStat(added: file.added, removed: file.removed),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _over = true),
      onExit: (_) => setState(() => _over = false),
      child: Container(
        decoration: BoxDecoration(
          color: (_over && !touch) || _down ? c.muted : null,
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
        ),
        child: Row(
          children: [
            if (widget.committing)
              IncludeBox(
                state: widget.included,
                label: '提交 ${parts.name}',
                disabled: conflicted,
                onToggle: widget.onInclude,
              ),
            Expanded(child: row),
            if (menu != null)
              DropMenu(
                handle: _menu,
                contextMenu: true,
                // 「⋯」：網頁端是按鈕右下角往左 4、往下 2（`rect.right - 4, rect.bottom + 2`）。
                place: (anchor) => (x: anchor.right - 4 * k, y: anchor.bottom + 2 * k, flipY: null),
                builder: (context, levels) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: menu(context, levels),
                ),
                anchor: (open, toggle) => InspIconButton(
                  icon: TapIcon.ellipsis,
                  label: '${parts.name} 的操作',
                  size: 16,
                  width: touch ? 40 : 28,
                  height: touch ? 44 : 32,
                  on: false,
                  onTap: toggle,
                ),
              )
            else
              ReviewBox(checked: widget.reviewed, label: '${parts.name} 已看', onToggle: widget.onReview),
          ],
        ),
      ),
    );
  }
}

/// 沒有改動（`.changes-clean`）：工作區干淨，底下寫分支與上游的距離，領先／落後時補快捷推送／拉取。
class _Clean extends StatelessWidget {
  const _Clean({required this.git, this.busy, this.onPull, this.onPush});

  final GitStatus? git;
  final String? busy;
  final VoidCallback? onPull;
  final VoidCallback? onPush;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final git = this.git;
    final sync = git == null ? '' : syncText(git);
    final needPull = git != null && git.behind > 0 && onPull != null;
    final needPush = git != null && git.ahead > 0 && onPush != null;
    final needUpstream =
        git != null && git.upstream == null && git.branch != null && git.head != null && onPush != null;
    return Padding(
      padding: EdgeInsets.fromLTRB(16 * k, 44 * k, 16 * k, 24 * k),
      child: Column(
        children: [
          TapIconView(TapIcon.circleCheck, size: 22 * k, stroke: 1.5, color: c.mutedFg),
          SizedBox(height: 4 * k + 6 * k),
          Text(
            '工作区干净',
            style: TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: c.fg),
          ),
          if (git?.branch != null) ...[
            SizedBox(height: 6 * k),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TapIconView(TapIcon.gitBranch, size: 13 * k, color: c.fg2),
                SizedBox(width: 5 * k),
                Text(git!.branch!, style: TapText.mono(11.1429, height: 16.7, color: c.fg2)),
              ],
            ),
          ],
          if (sync.isNotEmpty) ...[
            SizedBox(height: 6 * k),
            Text(sync, style: TapText.sans(11.1429, height: 16.7, color: c.mutedFg)),
          ],
          if (needPull || needPush || needUpstream) ...[
            SizedBox(height: 14 * k),
            Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              alignment: WrapAlignment.center,
              children: [
                if (needPull)
                  TapButton(
                    label: '拉取（↓${git.behind}）',
                    icon: TapIcon.arrowDownToLine,
                    iconSize: 14 * k,
                    small: true,
                    spin: busy == 'pull',
                    onPressed: busy != null ? null : onPull,
                  ),
                if (needPush)
                  TapButton(
                    label: '推送（↑${git.ahead}）',
                    icon: TapIcon.arrowUpFromLine,
                    iconSize: 14 * k,
                    small: true,
                    primary: true,
                    spin: busy == 'push',
                    onPressed: busy != null ? null : onPush,
                  )
                else if (needUpstream)
                  TapButton(
                    label: '推送并设置上游',
                    icon: TapIcon.arrowUpFromLine,
                    iconSize: 14 * k,
                    small: true,
                    spin: busy == 'push',
                    onPressed: busy != null ? null : onPush,
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// 跟上游差幾個提交（「领先 origin/main 2 个提交」）；沒有上游時是空的。
String syncText(GitStatus git) {
  final upstream = git.upstream;
  if (upstream == null) return '';
  if (git.ahead > 0 && git.behind > 0) return '领先 ${git.ahead}、落后 ${git.behind} 个提交';
  if (git.ahead > 0) return '领先 $upstream ${git.ahead} 个提交';
  if (git.behind > 0) return '落后 $upstream ${git.behind} 个提交';
  return '与 $upstream 同步';
}
