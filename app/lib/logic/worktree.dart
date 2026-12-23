// 會話的 git worktree：新會話表單用得到的規則（名稱、預填的名稱、目錄與分支）與倉庫資訊。
// 對應 web/src/worktree.ts 的 worktreeDir、sessionWorkPath、worktreeBranch、NAME_LIMIT、nameProblem、suggestName、
// WorktreeBases，與合併、同步、刪除那幾頁（lib/pages/worktree_sheets.dart）用的 liveWorktree、WorktreeStatus、compareText、
// mergeBlocker、conflictPrompt、fileList、removeQuery。測試在 test/logic/worktree_test.dart（搬自 worktree.test.ts）。
import 'dart:math' as math;

import '../api/models.dart' show Json, Session, Worktree;

/// worktree 的目錄，相對專案。
String worktreeDir(String name) => '.tap-code/worktrees/$name';

/// 會話實際的工作目錄：還在用的 worktree 裡對應專案的目錄，否則是專案目錄。
String? sessionWorkPath(Worktree? worktree, [String? project, String? directory]) {
  if (directory != null && directory.isNotEmpty) return directory;
  if (worktree == null || (worktree.removedAt ?? 0) != 0) return project;
  final prefix = worktree.prefix;
  return prefix != null && prefix.isNotEmpty ? '${worktree.path}/$prefix' : worktree.path;
}

/// worktree 的分支。
String worktreeBranch(String name) => 'tap/$name';

/// 名稱最多幾個字元（跟後端一樣）。
const worktreeNameLimit = 40;

final _namePattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$');

/// 名稱的規則與後端相同：英文字母、數字、`.` `_` `-`，以字母或數字開頭，最多 40 個字元；沒問題是 null。
String? worktreeNameProblem(String name) {
  final value = name.trim();
  if (value.isEmpty) return '填写 worktree 名称';
  if (value.length > worktreeNameLimit) return '名称最多 $worktreeNameLimit 个字符';
  if (!_namePattern.hasMatch(value) || value.endsWith('.') || value.endsWith('.lock') || value.contains('..')) {
    return '名称只能用英文字母、数字和 . _ -，以字母或数字开头';
  }
  return null;
}

/// 預填的名稱：wt-月日-四位十六進位，例如 wt-1016-a3f2。
String suggestWorktreeName([DateTime? now, double Function()? random]) {
  final at = now ?? DateTime.now();
  final day = '${at.month}'.padLeft(2, '0') + '${at.day}'.padLeft(2, '0');
  final value = (random ?? math.Random().nextDouble)();
  final tag = (value * 0x10000).floor().toRadixString(16).padLeft(4, '0');
  return 'wt-$day-$tag';
}

/// 新建會話表單要的倉庫資訊（`GET /projects/{id}/worktree/bases`）。
class WorktreeBases {
  const WorktreeBases({required this.repo, required this.commits, this.branch, this.branches = const []});

  factory WorktreeBases.fromJson(Json json) => WorktreeBases(
    repo: json['repo'] == true,
    commits: json['commits'] == true,
    branch: json['branch'] is String ? json['branch'] as String : null,
    branches: [
      if (json['branches'] is List)
        for (final item in json['branches'] as List)
          if (item is String) item,
    ],
  );

  final bool repo;

  /// 至少有一個提交（沒有提交的倉庫開不了 worktree）。
  final bool commits;

  /// 主工作目錄目前的分支；不在任何分支上時沒有。
  final String? branch;

  /// 可以當 base 的本地分支（最近有提交的在前）。
  final List<String> branches;

  /// 開得了 worktree（是倉庫、有提交）。
  bool get usable => repo && commits;

  /// 分支清單：目前的分支不在清單裡時放在最前面。
  List<String> get choices {
    final current = branch;
    return current != null && current.isNotEmpty && !branches.contains(current) ? [current, ...branches] : branches;
  }
}

/// 還在用的 worktree（從 Tap-Code 刪掉的不算）。
Worktree? liveWorktree(Session session) {
  final worktree = session.worktree;
  return worktree != null && (worktree.removedAt ?? 0) == 0 ? worktree : null;
}

/// worktree 現在的狀態（`GET /sessions/{id}/worktree`）。
class WorktreeStatus {
  const WorktreeStatus({
    this.exists = true,
    this.head,
    this.ahead,
    this.behind,
    this.merged = false,
    this.changes = 0,
    this.merging = false,
    this.conflicts = const [],
    this.mainBranch,
    this.mainChanges = 0,
    this.running = false,
  });

  factory WorktreeStatus.fromJson(Json json) => WorktreeStatus(
    exists: json['exists'] == true,
    head: json['head'] is String ? json['head'] as String : null,
    ahead: json['ahead'] is num ? (json['ahead'] as num).toInt() : null,
    behind: json['behind'] is num ? (json['behind'] as num).toInt() : null,
    merged: json['merged'] == true,
    changes: json['changes'] is num ? (json['changes'] as num).toInt() : 0,
    merging: json['merging'] == true,
    conflicts: _strings(json['conflicts']),
    mainBranch: json['mainBranch'] is String ? json['mainBranch'] as String : null,
    mainChanges: json['mainChanges'] is num ? (json['mainChanges'] as num).toInt() : 0,
    running: json['running'] == true,
  );

  final bool exists;

  /// worktree 目前所在的分支。
  final String? head;
  final int? ahead;
  final int? behind;

  /// 分支的改動都已經在 base 裡（合併過或壓縮合併過）。
  final bool merged;

  /// worktree 裡沒提交的檔案數。
  final int changes;

  /// 從 base 同步有衝突，停在合併中。
  final bool merging;
  final List<String> conflicts;

  /// 主工作目錄目前所在的分支。
  final String? mainBranch;
  final int mainChanges;

  /// 用這個 worktree 的 CLI 還在跑。
  final bool running;
}

List<String> _strings(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is String) item,
];

/// 合併的方式。
enum MergeMode { merge, squash }

/// 失敗時後端給的 `code`（dirty、unmerged、conflict、running）與相關檔案（網頁端的 WorktreeError）；[body] 是
/// ApiError 帶的那份 JSON。
({String? code, List<String> files}) worktreeFailure(Object? body) => body is Map
    ? (code: body['code'] is String ? body['code'] as String : null, files: _strings(body['files']))
    : (code: null, files: const <String>[]);

/// 刪除的查詢參數：只帶開著的選項。
String removeQuery({bool force = false, bool deleteBranch = false, bool forceBranch = false}) {
  final params = [
    if (force) 'force=1',
    if (deleteBranch) 'deleteBranch=1',
    if (deleteBranch && forceBranch) 'forceBranch=1',
  ];
  return params.isEmpty ? '' : '?${params.join('&')}';
}

/// 合併的請求內容：`commit` 是先把 worktree 裡沒提交的改動提交的提交信息。
Map<String, Object?> mergeBody(MergeMode mode, {String? message, String? commit}) => {
  'mode': mode.name,
  if ((message ?? '').trim().isNotEmpty) 'message': message!.trim(),
  if ((commit ?? '').trim().isNotEmpty) 'commit': commit!.trim(),
};

/// 和 base 比起來怎麼樣，一句話。
String compareText(WorktreeStatus status, String base) {
  final ahead = status.ahead;
  final behind = status.behind;
  if (ahead == null || behind == null) return '$base 或这个分支已经不在了';
  final parts = <String>[
    if (status.merged && ahead > 0) '改动已经都在 $base 里' else if (ahead > 0) '领先 $base $ahead 个提交',
    if (behind > 0) '$base 有 $behind 个新提交',
  ];
  return parts.isNotEmpty ? parts.join('，') : '和 $base 一样';
}

/// 不能合併回去的原因；可以時是 null。[committing]：合併前先把 worktree 裡沒提交的改動提交（提交之後就有新的提交
/// 可以合併）。
String? mergeBlocker(WorktreeStatus status, Worktree worktree, [bool committing = false]) {
  final base = worktree.base;
  if (status.ahead == null) return '$base 或 ${worktree.branch} 已经不在了';
  if (status.mainBranch != base) {
    return status.mainBranch != null && status.mainBranch!.isNotEmpty
        ? '主工作目录现在在 ${status.mainBranch} 分支上：先在主工作目录切换到 $base 再合并'
        : '主工作目录现在不在任何分支上：先切换到 $base 再合并';
  }
  if (committing && status.changes > 0) return null;
  if (status.ahead == 0) {
    return status.changes > 0 ? '改动还没提交：勾选上面的「先提交」，或请 agent 提交，再合并' : '${worktree.branch} 还没有新的提交';
  }
  if (status.merged) return '${worktree.branch} 的改动已经都在 $base 里了';
  return null;
}

/// 有衝突時給 CLI 的請求（你可以複製後貼進對話）。
String conflictPrompt(String base, List<String> files) {
  final list = files.take(8).join('、') + (files.length > 8 ? ' 等 ${files.length} 个文件' : '');
  return '从 $base 合并时有冲突（$list）。请解决这些冲突，确认能正常运行后提交这次合并。';
}

/// 列出前幾個檔案。
String fileList(List<String> files, [int limit = 4]) {
  final shown = files.take(limit).join('、');
  return files.length > limit ? '$shown 等 ${files.length} 个文件' : shown;
}

/// 確認畫面是哪一種。
enum WorktreeKind { merge, sync, remove }
