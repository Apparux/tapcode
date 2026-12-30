// 工作目錄的 git 狀態（後端唯讀執行 git status／diff --numstat，GET /sessions/{id}/git，之後由事件連線的 `git` 推送）。
// 對應 web/src/git.ts 的型別（GitFile、GitOperation、GitStatus、BranchChanges、GitDone）、錯誤類型（GitErrorKind、GitError）、
// 寫入操作的路徑（GIT_ACTIONS）與 totals、shortHash。查詢與寫入的程式在 lib/state/git_runner.dart。
import '../api/models.dart' show Json;

int _int(Object? value) => value is num ? value.toInt() : 0;

String? _string(Object? value) => value is String ? value : null;

/// 改了的一個檔案。`kind` 是 added、modified、deleted、renamed、untracked、conflicted。
class GitFile {
  const GitFile({
    required this.path,
    required this.kind,
    required this.added,
    required this.removed,
    this.binary = false,
    this.from,
  });

  factory GitFile.fromJson(Json json) => GitFile(
    path: _string(json['path']) ?? '',
    kind: _string(json['kind']) ?? '',
    added: _int(json['added']),
    removed: _int(json['removed']),
    binary: json['binary'] == true,
    from: _string(json['from']),
  );

  final String path;
  final String kind;
  final int added;
  final int removed;
  final bool binary;

  /// 改名前的路徑（只有 renamed）。
  final String? from;
}

/// 停在一半的合併、變基、拣选或还原。`kind` 是 merge、rebase、cherry-pick、revert。
class GitOperation {
  const GitOperation({required this.kind, this.subject, this.step});

  factory GitOperation.fromJson(Json json) {
    final step = json['step'];
    return GitOperation(
      kind: _string(json['kind']) ?? '',
      subject: _string(json['subject']),
      step: step is List && step.length == 2 && step[0] is num && step[1] is num
          ? ((step[0] as num).toInt(), (step[1] as num).toInt())
          : null,
    );
  }

  final String kind;

  /// 合併進來的分支、正在變基的分支，或拣选／还原的提交。
  final String? subject;

  /// 變基的進度：（第幾個, 共幾個）。
  final (int, int)? step;
}

class GitStatus {
  const GitStatus({
    required this.repo,
    this.branch,
    this.upstream,
    this.ahead = 0,
    this.behind = 0,
    this.files = const [],
    this.truncated = false,
    this.head,
    this.operation,
  });

  factory GitStatus.fromJson(Json json) {
    final files = json['files'];
    final operation = json['operation'];
    return GitStatus(
      repo: json['repo'] == true,
      branch: _string(json['branch']),
      upstream: _string(json['upstream']),
      ahead: _int(json['ahead']),
      behind: _int(json['behind']),
      files: [
        if (files is List)
          for (final file in files)
            if (file is Map) GitFile.fromJson(file.cast<String, dynamic>()),
      ],
      truncated: json['truncated'] == true,
      head: _string(json['head']),
      operation: operation is Map ? GitOperation.fromJson(operation.cast<String, dynamic>()) : null,
    );
  }

  final bool repo;
  final String? branch;

  /// 追蹤的上游分支（例如 origin/main）；沒有上游時省略。
  final String? upstream;
  final int ahead;
  final int behind;
  final List<GitFile> files;
  final bool truncated;

  /// HEAD 的完整 hash；游離 HEAD 時沒有 branch、只有它。還沒有提交時省略。
  final String? head;
  final GitOperation? operation;
}

/// 改動檔案的增刪行數合計（頂欄與狀態列的 +N −M）。
({int added, int removed}) totals(Iterable<GitFile> files) => files.fold((
  added: 0,
  removed: 0,
), (sum, file) => (added: sum.added + file.added, removed: sum.removed + file.removed));

/// 短 hash（7 位）。
String shortHash(String hash) => hash.length > 7 ? hash.substring(0, 7) : hash;

/// 「对比分支」：這個分支相對預設分支分岔點的改動（GET /sessions/{id}/git/compare；沒有可比的分支時後端回 null）。
class BranchChanges {
  const BranchChanges({required this.base, required this.commits, required this.files, required this.truncated});

  factory BranchChanges.fromJson(Json json) {
    final files = json['files'];
    return BranchChanges(
      base: _string(json['base']) ?? '',
      commits: _int(json['commits']),
      files: [
        if (files is List)
          for (final file in files)
            if (file is Map) GitFile.fromJson(file.cast<String, dynamic>()),
      ],
      truncated: json['truncated'] == true,
    );
  }

  final String base;
  final int commits;
  final List<GitFile> files;
  final bool truncated;
}

/// 後端的錯誤類型（見 server/src/git/cmd.rs 的 Kind）。名稱照網頁端（`not_merged` 寫成 notMerged）。
enum GitErrorKind {
  auth,
  network,
  conflict,
  notMerged,
  dirty,
  noUpstream,
  rejected,
  locked,
  identity,
  nothing,
  checkedOut,
  invalid,
  timeout,
  other;

  /// 後端送的字串（`not_merged`）換成這裡的名稱；認不得的是 other。
  static GitErrorKind parse(Object? value) => switch (value) {
    'auth' => auth,
    'network' => network,
    'conflict' => conflict,
    'not_merged' => notMerged,
    'dirty' => dirty,
    'no_upstream' => noUpstream,
    'rejected' => rejected,
    'locked' => locked,
    'identity' => identity,
    'nothing' => nothing,
    'checked_out' => checkedOut,
    'invalid' => invalid,
    'timeout' => timeout,
    _ => other,
  };
}

/// git 操作失敗：給人看的原因、錯誤類型（介面照它給下一步）與 git 自己的錯誤訊息（帳密已遮掉）。
class GitError implements Exception {
  const GitError(this.message, this.kind, [this.detail = '']);

  /// 後端回的錯誤（`{"error", "kind", "detail"}`）。
  factory GitError.fromBody(Object? body, String fallback) {
    final json = body is Map ? body : const {};
    final error = json['error'];
    return GitError(
      error is String && error.isNotEmpty ? error : fallback,
      GitErrorKind.parse(json['kind']),
      _string(json['detail']) ?? '',
    );
  }

  final String message;
  final GitErrorKind kind;
  final String detail;

  @override
  String toString() => message;
}

/// 寫入操作做完：新的 git 狀態與給人看的結果；拉取時本地與上游各有新的提交要選合併或變基（[choice]）；做完了但有後續要
/// 處理（例如提交成功、推送失敗）時是 [warning]（後端的錯誤內容）。
class GitDone {
  const GitDone({this.status, required this.message, this.choice, this.warning});

  factory GitDone.fromJson(Json json) {
    final status = json['status'];
    final choice = json['choice'];
    final warning = json['warning'];
    return GitDone(
      status: status is Map ? status.cast<String, dynamic>() : null,
      message: _string(json['message']) ?? '',
      choice: choice is Map ? choice.cast<String, dynamic>() : null,
      warning: warning is Map ? warning.cast<String, dynamic>() : null,
    );
  }

  /// 後端回的新狀態（照原樣，給 GitFeed 換上）。
  final Json? status;
  final String message;
  final Json? choice;
  final Json? warning;

  /// warning 換成 GitError（提交成功、推送失敗時用來給推送的下一步）。
  GitError? get warningError => warning == null
      ? null
      : GitError(
          (_string(warning!['error']) ?? '').isNotEmpty ? warning!['error'] as String : '操作没有全部完成',
          GitErrorKind.parse(warning!['kind']),
          _string(warning!['detail']) ?? '',
        );
}

/// 寫入操作的名稱與後端路徑（`POST /sessions/{id}/git/<path>`）。
const gitActions = {
  'commit': 'commit',
  'discard': 'discard',
  'revertHunk': 'revert-hunk',
  'createPull': 'pr',
  'resolve': 'resolve',
  'checkout': 'checkout',
  'createBranch': 'branches',
  'deleteBranch': 'branches/delete',
  'merge': 'merge',
  'rebase': 'rebase',
  'fetch': 'fetch',
  'update': 'update',
  'pull': 'pull',
  'push': 'push',
  'abort': 'abort',
  'continue': 'continue',
  'skip': 'skip',
  'stash': 'stash',
  'unstash': 'unstash',
  'cherryPick': 'cherry-pick',
  'revert': 'revert',
  'reset': 'reset',
  'tag': 'tag',
  'pushTag': 'tags/push',
  'deleteTag': 'tags/delete',
  'detach': 'detach',
};

/// 提交上的一個分支或標籤：`kind` 是 head、local、remote、tag；[synced] 是本地分支在遠端的同名分支（同一個提交上，合成一個）。
class RefLabel {
  const RefLabel({required this.name, required this.kind, this.current = false, this.synced});

  factory RefLabel.fromJson(Json json) =>
      RefLabel(name: _string(json['name']) ?? '', kind: _string(json['kind']) ?? '', current: json['current'] == true);

  final String name;
  final String kind;
  final bool current;
  final String? synced;

  RefLabel withSynced(String remote) => RefLabel(name: name, kind: kind, current: current, synced: remote);

  @override
  bool operator ==(Object other) =>
      other is RefLabel &&
      other.name == name &&
      other.kind == kind &&
      other.current == current &&
      other.synced == synced;

  @override
  int get hashCode => Object.hash(name, kind, current, synced);

  @override
  String toString() => '$kind:$name${current ? '*' : ''}${synced == null ? '' : '~$synced'}';
}

/// 一個提交上的分支與標籤，整理成要畫的小膠囊（網頁端 git.ts 的 compactRefs）：本地分支 X 和 origin/X 在同一個提交上時只畫 X
/// （帶「已同步」的記號），順序是 HEAD、目前的分支、其他本地分支、遠端分支、標籤。
List<RefLabel> compactRefs(List<RefLabel> refs) {
  final absorbed = <String>{};
  final locals = <RefLabel>[];
  for (final ref in refs) {
    if (ref.kind != 'local') continue;
    final remote = refs
        .where(
          (other) => other.kind == 'remote' && !absorbed.contains(other.name) && other.name.endsWith('/${ref.name}'),
        )
        .firstOrNull;
    if (remote != null) absorbed.add(remote.name);
    locals.add(remote != null ? ref.withSynced(remote.name) : ref);
  }
  int rank(RefLabel ref) => ref.kind == 'head'
      ? 0
      : ref.current
      ? 1
      : ref.kind == 'local'
      ? 2
      : ref.kind == 'remote'
      ? 3
      : 4;
  final list = [...locals, ...refs.where((ref) => ref.kind != 'local' && !absorbed.contains(ref.name))];
  // 照 rank 排、同一級照原本的順序（JS 的 sort 是穩定的）。
  final indexed = [for (final (index, ref) in list.indexed) (index, ref)]
    ..sort((a, b) {
      final order = rank(a.$2).compareTo(rank(b.$2));
      return order != 0 ? order : a.$1.compareTo(b.$1);
    });
  return [for (final (_, ref) in indexed) ref];
}

List<String> _strings(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is String) item,
];

List<RefLabel> _refs(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is Map) RefLabel.fromJson(item.cast<String, dynamic>()),
];

/// 提交圖的一個提交（`GET /sessions/{id}/git/log`）。時間是 Unix 秒。
class LogCommit {
  const LogCommit({
    required this.hash,
    required this.parents,
    required this.author,
    required this.at,
    required this.refs,
    required this.subject,
  });

  factory LogCommit.fromJson(Json json) => LogCommit(
    hash: _string(json['hash']) ?? '',
    parents: _strings(json['parents']),
    author: _string(json['author']) ?? '',
    at: _int(json['at']),
    refs: _refs(json['refs']),
    subject: _string(json['subject']) ?? '',
  );

  final String hash;
  final List<String> parents;
  final String author;
  final int at;
  final List<RefLabel> refs;
  final String subject;
}

/// 一個提交的詳情（`GET /sessions/{id}/git/commits/<hash>`）。時間是 Unix 秒。
class CommitDetail {
  const CommitDetail({
    required this.hash,
    required this.parents,
    required this.author,
    required this.email,
    this.committer = '',
    required this.at,
    required this.subject,
    required this.body,
    required this.refs,
    required this.files,
    required this.truncated,
  });

  factory CommitDetail.fromJson(Json json) => CommitDetail(
    hash: _string(json['hash']) ?? '',
    parents: _strings(json['parents']),
    author: _string(json['author']) ?? '',
    email: _string(json['email']) ?? '',
    committer: _string(json['committer']) ?? '',
    at: _int(json['at']),
    subject: _string(json['subject']) ?? '',
    body: _string(json['body']) ?? '',
    refs: _refs(json['refs']),
    files: [
      for (final item in json['files'] as List? ?? const [])
        if (item is Map) GitFile.fromJson(item.cast<String, dynamic>()),
    ],
    truncated: json['truncated'] == true,
  );

  final String hash;
  final List<String> parents;
  final String author;
  final String email;

  /// 提交者（跟作者不同時才寫出來）。
  final String committer;
  final int at;
  final String subject;
  final String body;
  final List<RefLabel> refs;
  final List<GitFile> files;
  final bool truncated;
}

// ── PR 與 CI（後端 git/pr.rs，用伺服器上的 gh；網頁端 git.ts 的 Check、Pull、PullInfo、checkTally） ──

/// 一項檢查（CI）：PR 的 statusCheckRollup，或沒有 PR 時最新提交（或上游最新提交）的 GitHub Actions。
/// [state] 是 pass、fail、pending、skip；排隊中的工作維持 pending 並以 [queued] 為 true 區分（相容舊版）。
class Check {
  const Check({
    required this.name,
    required this.state,
    this.queued = false,
    this.url,
    this.createdAt,
    this.startedAt,
    this.updatedAt,
  });

  factory Check.fromJson(Json json) {
    final rawState = _string(json['state']) ?? 'skip';
    final isQueued = json['queued'] == true || rawState == 'queued';
    return Check(
      name: _string(json['name']) ?? '',
      state: rawState == 'queued' ? 'pending' : rawState,
      queued: isQueued,
      url: _string(json['url']),
      createdAt: _string(json['createdAt']),
      startedAt: _string(json['startedAt']),
      updatedAt: _string(json['updatedAt']),
    );
  }

  final String name;
  final String state;
  final bool queued;
  final String? url;
  final String? createdAt;
  final String? startedAt;
  final String? updatedAt;

  /// 供介面呈現用的狀態鍵：排隊中的工作顯示為 queued，其餘沿用 [state]。
  String get displayState => queued ? 'queued' : state;

  /// 是否仍在執行或排隊中（需要每 30 秒重新查詢）。
  bool get isActive => state == 'pending' || queued;

  bool sameContent(Check other) =>
      name == other.name &&
      state == other.state &&
      queued == other.queued &&
      url == other.url &&
      createdAt == other.createdAt &&
      startedAt == other.startedAt &&
      updatedAt == other.updatedAt;
}

List<Check> _checks(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is Map) Check.fromJson(item.cast<String, dynamic>()),
];

/// 一個 PR：[state] 是 open、closed、merged；[review] 是 approved、changes_requested、review_required。
class Pull {
  const Pull({
    required this.number,
    required this.title,
    this.body = '',
    required this.url,
    required this.state,
    this.draft = false,
    this.review,
    this.baseRef,
    this.headRef,
    this.mergeState,
    this.checks = const [],
  });

  factory Pull.fromJson(Json json) => Pull(
    number: _int(json['number']),
    title: _string(json['title']) ?? '',
    body: _string(json['body']) ?? '',
    url: _string(json['url']) ?? '',
    state: _string(json['state']) ?? 'open',
    draft: json['draft'] == true,
    review: _string(json['review']),
    baseRef: _string(json['baseRef']),
    headRef: _string(json['headRef']),
    mergeState: _string(json['mergeState']),
    checks: _checks(json['checks']),
  );

  final int number;
  final String title;
  final String body;
  final String url;
  final String state;
  final bool draft;
  final String? review;
  final String? baseRef;
  final String? headRef;
  final String? mergeState;
  final List<Check> checks;

  bool sameCoreFields(Pull other) =>
      number == other.number &&
      state == other.state &&
      draft == other.draft &&
      title == other.title &&
      body == other.body;

  bool sameContent(Pull other) {
    if (!sameCoreFields(other) ||
        url != other.url ||
        review != other.review ||
        baseRef != other.baseRef ||
        headRef != other.headRef ||
        mergeState != other.mergeState ||
        checks.length != other.checks.length) {
      return false;
    }
    for (var i = 0; i < checks.length; i++) {
      if (!checks[i].sameContent(other.checks[i])) return false;
    }
    return true;
  }
}

/// 目前分支的 PR 與 CI（`GET /sessions/{id}/git/pr`）：[available] 是伺服器上的 gh 能用（裝了、登入了、遠端在 GitHub），
/// 不能用時 [reason] 寫原因；[base] 是預設分支（建 PR 時合進哪裡）；沒有 PR 時 [checks] 是最新提交（本機領先上游時
/// 直接查上游分支最新提交）的 GitHub Actions，[commit]、[commitSource]、[upstream]、[ahead]、[behind] 說明對應提交與進度差。
/// 剛推送後上游與本機同步但 GitHub 尚未建立工作流程時，[waitingForRuns] 為 true，前端會在短時間內重試。
class PullInfo {
  const PullInfo({
    required this.available,
    this.reason,
    this.branch,
    this.base,
    this.defaultBase,
    this.pr,
    this.checks = const [],
    this.commit,
    this.commitSource,
    this.upstream,
    this.ahead = 0,
    this.behind = 0,
    this.waitingForRuns = false,
    this.previousCommit,
    this.previousChecks = const [],
  });

  factory PullInfo.fromJson(Json json) => PullInfo(
    available: json['available'] == true,
    reason: _string(json['reason']),
    branch: _string(json['branch']),
    base: _string(json['base']),
    defaultBase: _string(json['defaultBase']),
    pr: json['pr'] is Map ? Pull.fromJson((json['pr'] as Map).cast<String, dynamic>()) : null,
    checks: _checks(json['checks']),
    commit: _string(json['commit']),
    commitSource: _string(json['commitSource']),
    upstream: _string(json['upstream']),
    ahead: _int(json['ahead']),
    behind: _int(json['behind']),
    waitingForRuns: json['waitingForRuns'] == true,
  );

  final bool available;
  final String? reason;
  final String? branch;
  final String? base;
  final String? defaultBase;
  final Pull? pr;
  final List<Check> checks;
  final String? commit;
  final String? commitSource;
  final String? upstream;
  final int ahead;
  final int behind;
  final bool waitingForRuns;

  /// 等待新提交建立 Actions 期間，前端暫時保留的上一筆提交與紀錄（非後端欄位）。
  final String? previousCommit;
  final List<Check> previousChecks;

  PullInfo withWaiting({bool? waitingForRuns, String? previousCommit, List<Check>? previousChecks}) => PullInfo(
    available: available,
    reason: reason,
    branch: branch,
    base: base,
    defaultBase: defaultBase,
    pr: pr,
    checks: checks,
    commit: commit,
    commitSource: commitSource,
    upstream: upstream,
    ahead: ahead,
    behind: behind,
    waitingForRuns: waitingForRuns ?? this.waitingForRuns,
    previousCommit: previousCommit,
    previousChecks: previousChecks ?? const [],
  );
}

/// 建立 PR 表單預填資料（`GET /sessions/{id}/git/pr/prefill`）。
class PullPrefill {
  const PullPrefill({
    this.branch,
    required this.base,
    this.bases = const [],
    this.commitCount = 0,
    this.title = '',
    this.body = '',
  });

  factory PullPrefill.fromJson(Json json) => PullPrefill(
    branch: _string(json['branch']),
    base: _string(json['base']) ?? '',
    bases: _strings(json['bases']),
    commitCount: _int(json['commitCount']),
    title: _string(json['title']) ?? '',
    body: _string(json['body']) ?? '',
  );

  final String? branch;
  final String base;
  final List<String> bases;
  final int commitCount;
  final String title;
  final String body;
}

/// GitHub Actions 失敗日誌摘錄（`GET /sessions/{id}/git/pr/checks/log`）。
class PullCheckLog {
  const PullCheckLog({this.name, required this.runId, this.jobId, required this.log, this.truncated = false});

  factory PullCheckLog.fromJson(Json json) => PullCheckLog(
    name: _string(json['name']),
    runId: _string(json['runId']) ?? '',
    jobId: _string(json['jobId']),
    log: _string(json['log']) ?? '',
    truncated: json['truncated'] == true,
  );

  final String? name;
  final String runId;
  final String? jobId;
  final String log;
  final bool truncated;
}

/// 該檢查是否為可讀取失敗日誌的 GitHub Actions 失敗項。
bool canReadActionsCheckLog(Check check) => check.state == 'fail' && (check.url ?? '').contains('/actions/runs/');

/// 將失敗的 CI 檢查日誌整理為交給 CLI 修復的提示詞（不自動送出）。
String formatCheckFixPrompt(String checkName, String log) =>
    'CI 检查「$checkName」未通过，请根据以下失败日志定位原因并修复：\n\n```text\n${log.trimRight()}\n```';

/// 將自動產生的片段寫入輸入框草稿：草稿為空或等於上一次未改動的自動片段時直接替換，否則換行附加。
String applyAutoFilledSnippet(String currentDraft, String snippet, {String? previousSnippet}) {
  if (currentDraft.trim().isEmpty) return snippet;
  if (previousSnippet != null && previousSnippet.isNotEmpty) {
    if (currentDraft == previousSnippet) return snippet;
    final tail = '\n$previousSnippet';
    if (currentDraft.endsWith(tail)) {
      return '${currentDraft.substring(0, currentDraft.length - tail.length)}\n$snippet';
    }
  }
  return '${currentDraft.trimRight()}\n$snippet';
}

/// 檢查的合計：通过、失败、进行中、排队、略过各幾個。
({int pass, int fail, int pending, int queued, int skip}) checkTally(List<Check> checks) {
  var pass = 0, fail = 0, pending = 0, queued = 0, skip = 0;
  for (final check in checks) {
    if (check.queued) {
      queued++;
      continue;
    }
    switch (check.state) {
      case 'pass':
        pass++;
      case 'fail':
        fail++;
      case 'pending':
        pending++;
      default:
        skip++;
    }
  }
  return (pass: pass, fail: fail, pending: pending, queued: queued, skip: skip);
}

/// 單一檢查或工作流程的中文狀態標籤：统一使用「通过 / 失败 / 进行中 / 排队 / 略过」。
String checkStateLabel(String state, {bool queued = false}) {
  if (queued || state == 'queued') return '排队';
  return switch (state) {
    'pass' => '通过',
    'fail' => '失败',
    'pending' => '进行中',
    _ => '略过',
  };
}

/// 格式化工作流程耗時：「8 秒」「3 分 5 秒」「1 小时 2 分」。
String formatCheckDuration(Duration duration) {
  final totalSeconds = duration.inSeconds;
  if (totalSeconds <= 0) return '< 1 秒';
  if (totalSeconds < 60) return '$totalSeconds 秒';
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  if (minutes < 60) return seconds == 0 ? '$minutes 分' : '$minutes 分 $seconds 秒';
  final hours = minutes ~/ 60;
  final restMinutes = minutes % 60;
  return restMinutes == 0 ? '$hours 小时' : '$hours 小时 $restMinutes 分';
}

/// 計算單一工作流程的用時文字；排隊中或缺少有效時間時為 null。
String? checkDurationText(Check check, {DateTime? now}) {
  if (check.queued || check.state == 'queued') return null;
  final start = DateTime.tryParse(check.startedAt ?? '') ?? DateTime.tryParse(check.createdAt ?? '');
  if (start == null) return null;
  if (check.state == 'pending') {
    final current = (now ?? DateTime.now()).toUtc();
    final diff = current.difference(start.toUtc());
    return formatCheckDuration(diff.isNegative ? Duration.zero : diff);
  }
  final end = DateTime.tryParse(check.updatedAt ?? '');
  if (end == null) return null;
  final diff = end.toUtc().difference(start.toUtc());
  if (diff.isNegative) return null;
  return formatCheckDuration(diff);
}

/// 提交的 8 碼短 hash。
String? shortCommitHash(String? sha) {
  final trimmed = sha?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  return trimmed.length > 8 ? trimmed.substring(0, 8) : trimmed;
}

/// 組合 GitHub Actions 對應提交與本機領先／落後說明的各段，方便將短 hash 以等寬字體呈現。
({String prefix, String? hash, String? detail})? actionsCommitParts(PullInfo info) {
  final hash = shortCommitHash(info.commit);
  final fromUpstream = info.commitSource == 'upstream';
  if (hash == null && !fromUpstream && info.ahead == 0 && info.behind == 0) return null;
  final prefix = fromUpstream ? '已推送的最新提交' : '当前提交';
  final String? detail;
  if (info.ahead > 0 && info.behind > 0) {
    detail = '本机领先 ${info.ahead} 个提交、落后 ${info.behind} 个提交';
  } else if (info.ahead > 0) {
    detail = fromUpstream ? '本机领先 ${info.ahead} 个提交，尚未推送' : '本机领先 ${info.ahead} 个提交';
  } else if (info.behind > 0) {
    detail = '本机落后 ${info.behind} 个提交';
  } else {
    detail = null;
  }
  return (prefix: prefix, hash: hash, detail: detail);
}

/// GitHub Actions 對應提交與本機領先／落後說明的完整文字。
String? actionsCommitNote(PullInfo info) {
  final parts = actionsCommitParts(info);
  if (parts == null) return null;
  final head = parts.hash == null ? parts.prefix : '${parts.prefix} ${parts.hash}';
  return parts.detail == null ? head : '$head · ${parts.detail}';
}
