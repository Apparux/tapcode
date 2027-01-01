// 右側欄（電腦）與手機的「详情／改动／文件…」面板的狀態與純函式。對應 web/src/inspector.ts（分頁、範圍、打開的檔案、
// 「已看」的標記、從對話紀錄整理編輯）、changeScopes.ts（「改动」頂上那一排的範圍與前後翻輪）與 iconTabs.ts（分頁列的
// 方向鍵）；測試在 test/logic/inspector_test.dart（搬自 inspector.test.ts、changeScopes.test.ts、iconTabs.test.ts）。
// 每個會話的面板狀態記在記憶體裡（換會話再回來、面板收起再打開時還在原處，跟網頁端一樣不存檔）；「已看」存在這台裝置
// （lib/state/prefs.dart 的 reviewed）。
import 'package:flutter/foundation.dart';

import 'files.dart' show summaryPath;
import 'transcript.dart';

/// 看哪一段改動：工作區（git，未提交的）、對比預設分支、這段對話、上一輪，或某一輪（那一輪提問的 key）。
enum ScopeKind { git, branch, chat, last, turn }

@immutable
class ChangeScope {
  const ChangeScope._(this.kind, [this.prompt]);

  static const git = ChangeScope._(ScopeKind.git);
  static const branch = ChangeScope._(ScopeKind.branch);
  static const chat = ChangeScope._(ScopeKind.chat);
  static const last = ChangeScope._(ScopeKind.last);

  /// 某一輪（那一輪提問的 key）。
  const ChangeScope.turn(String prompt) : this._(ScopeKind.turn, prompt);

  final ScopeKind kind;

  /// 只有 turn 有。
  final String? prompt;

  @override
  bool operator ==(Object other) => other is ChangeScope && other.kind == kind && other.prompt == prompt;

  @override
  int get hashCode => Object.hash(kind, prompt);

  @override
  String toString() => prompt == null ? kind.name : '${kind.name}:$prompt';
}

/// 分頁：详情（會話的狀態、屬性、用量與圖表）排第一，也是預設打開的分頁；交付是這一輪的證據與驗收；子代理是這段對話開過
/// 的子代理（用過才有）；Git 是提交圖，终端是會話底下的 shell。
enum InspectorTab { team, details, result, agents, changes, files, git, terminal }

/// 「文件」裡打開的東西：一個檔案，或對話裡交出的計畫。
@immutable
class FileTarget {
  const FileTarget.file(String this.path) : key = null;
  const FileTarget.plan(String this.key) : path = null;

  /// 檔案的路徑（plan 時是 null）。
  final String? path;

  /// 計畫那一項的 key（file 時是 null）。
  final String? key;

  bool get isPlan => key != null;

  @override
  bool operator ==(Object other) => other is FileTarget && other.path == path && other.key == key;

  @override
  int get hashCode => Object.hash(path, key);
}

/// 「Git」的提交圖看哪些分支（web/src/git.ts 的 LogScope）。
enum LogScope { all, current, local, remote }

const Object _keep = Object();

@immutable
class InspectorView {
  const InspectorView({
    this.tab = InspectorTab.details,
    this.scope = ChangeScope.git,
    this.diff,
    this.file,
    this.query = '',
    this.open = const [],
    this.commit,
    this.commitFile,
    this.logScope = LogScope.all,
    this.logQuery = '',
    this.compose = 0,
    this.openPullCreate = 0,
    this.agent,
    this.result,
  });

  final InspectorTab tab;
  final ChangeScope scope;

  /// 「改动」裡正在看 diff 的檔案。
  final String? diff;

  /// 「文件」裡正在預覽的檔案。
  final FileTarget? file;
  final String query;

  /// 檔案樹裡展開的目錄。
  final List<String> open;

  /// 「Git」裡打開的提交（完整 hash）。
  final String? commit;

  /// 「Git」裡正在看 diff 的檔案（在 commit 裡）。
  final String? commitFile;

  /// 「Git」的提交圖看哪些分支、搜尋什麼。
  final LogScope logScope;
  final String logQuery;

  /// 「提交代码…」打開「改动」時換一個值：提交說明拿到焦點。
  final int compose;

  /// 從其他分頁點「建立 PR…」跳轉至「Git」時遞增：自動展開建立 PR 表單。
  final int openPullCreate;

  /// 「子代理」裡正在看過程的那一個（子代理 id）。
  final String? agent;

  /// 「交付」看哪一輪（提問的 key）；null 是最後做完的那一輪。
  final String? result;

  /// 改幾個欄位（網頁端的 ViewPatch）：可以是 null 的欄位沒給就不動，給了 null 就清掉。
  InspectorView patch({
    InspectorTab? tab,
    ChangeScope? scope,
    Object? diff = _keep,
    Object? file = _keep,
    String? query,
    List<String>? open,
    Object? commit = _keep,
    Object? commitFile = _keep,
    LogScope? logScope,
    String? logQuery,
    int? compose,
    int? openPullCreate,
    Object? agent = _keep,
    Object? result = _keep,
  }) => InspectorView(
    tab: tab ?? this.tab,
    scope: scope ?? this.scope,
    diff: identical(diff, _keep) ? this.diff : diff as String?,
    file: identical(file, _keep) ? this.file : file as FileTarget?,
    query: query ?? this.query,
    open: open ?? this.open,
    commit: identical(commit, _keep) ? this.commit : commit as String?,
    commitFile: identical(commitFile, _keep) ? this.commitFile : commitFile as String?,
    logScope: logScope ?? this.logScope,
    logQuery: logQuery ?? this.logQuery,
    compose: compose ?? this.compose,
    openPullCreate: openPullCreate ?? this.openPullCreate,
    agent: identical(agent, _keep) ? this.agent : agent as String?,
    result: identical(result, _keep) ? this.result : result as String?,
  );
}

const defaultView = InspectorView();

final _views = <String, ValueNotifier<InspectorView>>{};

/// 一個會話的面板狀態：換會話再回來（或面板收起再打開）時還在原處（網頁端 useInspectorView 的 views，記在記憶體裡）。
ValueNotifier<InspectorView> inspectorViewOf(String session) =>
    _views.putIfAbsent(session, () => ValueNotifier(defaultView));

/// 測試用：清掉記著的面板狀態。
@visibleForTesting
void clearInspectorViews() => _views.clear();

final _scrolls = <String, double>{};

/// 清單的捲動位置（不經過狀態，捲動時不重畫）。
void rememberScroll(String session, String part, double top) => _scrolls['$session\n$part'] = top;
double recallScroll(String session, String part) => _scrolls['$session\n$part'] ?? 0;

/// 最多替幾個會話記「已看」（最近用過的優先）。
const reviewedKeep = 40;

/// 存起來的「已看」：會話 → 最後改的時刻與標記（鍵是「範圍\n路徑」，值是 [reviewMark]）。
typedef ReviewedStore = Map<String, ({int at, Map<String, String> files})>;

/// 存一個會話的「已看」（網頁端的 saveReviewed）：空的就刪掉那個會話；只留最近用過的 [reviewedKeep] 個會話。
ReviewedStore savedReviewed(ReviewedStore store, String session, Map<String, String> files, int now) {
  final next = {...store};
  if (files.isNotEmpty) {
    next[session] = (at: now, files: files);
  } else {
    next.remove(session);
  }
  final kept = next.entries.toList()..sort((a, b) => b.value.at.compareTo(a.value.at));
  return Map.fromEntries(kept.take(reviewedKeep));
}

/// 「已看」記的是當時的增刪行數：數字變了（檔案又改了）就自動取消。
String reviewMark({String? kind, required int added, required int removed}) => '${kind ?? 'edit'}:$added:$removed';

/// 一個要記「已看」的檔案（git 的改動，或對話裡的編輯）。
typedef ReviewFile = ({String path, String? kind, int added, int removed});

/// 去掉這個範圍裡增刪行數已經不同的標記；清單完整（沒有截斷）時，已經不在清單裡的（例如提交了）也去掉，之後同一個路徑
/// 再出現相同的數字不會直接算已看。沒有變動時傳回原物件。
Map<String, String> staleRemoved(
  Map<String, String> marks,
  String scope,
  List<ReviewFile> files, {
  bool complete = true,
}) {
  final prefix = '$scope\n';
  final current = {
    for (final file in files) file.path: reviewMark(kind: file.kind, added: file.added, removed: file.removed),
  };
  var next = marks;
  for (final MapEntry(key: id, value: mark) in marks.entries) {
    if (!id.startsWith(prefix)) continue;
    final now = current[id.substring(prefix.length)];
    if (now == mark || (now == null && !complete)) continue;
    if (identical(next, marks)) next = {...marks};
    next.remove(id);
  }
  return next;
}

/// 對話紀錄裡一個檔案的編輯（同一個檔案改了幾次，區塊依時間接在一起）。
class ChatEdit {
  ChatEdit(this.path);

  final String path;
  var added = 0;
  var removed = 0;
  final hunks = <Hunk>[];
  var truncated = false;
}

/// 對話紀錄裡的編輯，依檔案合併（同一個檔案改了幾次，區塊依時間接在一起）；最後改的在前。[prompt] 是 null 時是整段對話，
/// 不然是那一輪（從那則提問起，到下一則提問或那一輪的收尾列）。
List<ChatEdit> transcriptEdits(Timeline timeline, {String? prompt}) {
  final files = <String, ChatEdit>{};
  var active = prompt == null;
  for (final item in timeline.items) {
    if (prompt != null) {
      if (item.key == prompt) {
        active = true;
      } else if (active && item is UserItem && item.queued != true) {
        break;
      }
    }
    if (active && item is StepsItem) {
      for (final step in item.steps) {
        final result = step is ToolStep ? step.result : null;
        if (step is! ToolStep || !editTools.contains(step.name) || result == null || !result.ok) continue;
        final path = summaryPath(step.summary);
        if (path.isEmpty) continue;
        final file = files.remove(path) ?? ChatEdit(path);
        file.added += result.added ?? 0;
        file.removed += result.removed ?? 0;
        file.hunks.addAll(result.diff ?? const []);
        file.truncated = file.truncated || result.truncated == true;
        files[path] = file;
      }
    }
    if (prompt != null && item is TurnItem && item.prompt == prompt) break;
  }
  return files.values.toList().reversed.toList();
}

/// 「上一轮」：最後一則你的提問（工作中插入的訊息不算）；那一輪還在進行時也算。
String? lastPrompt(Timeline timeline) {
  for (var index = timeline.items.length - 1; index >= 0; index--) {
    final item = timeline.items[index];
    if (item is UserItem && item.queued != true) return item.key;
  }
  return null;
}

// ── 「改动」頂上那一排（web/src/changeScopes.ts） ──

/// 「改动」頂上那一排的一格：上一轮（看著哪一輪都是它）、未提交、对比分支、这段对话。
enum ScopeChipId { turn, git, branch, chat }

typedef ScopeChip = ({ScopeChipId id, String label, String title, ChangeScope scope});

/// 看著的範圍是哪一格：上一轮與某一輪都是「上一轮」那一格（某一輪在它下面那一列前後切換）。
ScopeChipId chipOf(ChangeScope scope) => switch (scope.kind) {
  ScopeKind.last || ScopeKind.turn => ScopeChipId.turn,
  ScopeKind.git => ScopeChipId.git,
  ScopeKind.branch => ScopeChipId.branch,
  ScopeKind.chat => ScopeChipId.chat,
};

/// 可以對比的分支：跟哪個分支比、分岔之後幾個提交。
typedef BranchBase = ({String base, int commits});

/// 那一排有哪幾格：還沒有提問時沒有「上一轮」，不是 git 倉庫時沒有「未提交」「对比分支」，沒有可以對比的分支（或還沒
/// 讀到）時沒有「对比分支」。看著的那一格一定在（例如從回覆的 +N −M 打開某一輪）。
List<ScopeChip> scopeChips({required bool repo, BranchBase? branch, String? last, required ChangeScope scope}) => [
  if (last != null || chipOf(scope) == ScopeChipId.turn)
    (id: ScopeChipId.turn, label: '上一轮', title: '只看最后一轮提问之后编辑的文件，下面可以往前翻', scope: ChangeScope.last),
  if (repo) (id: ScopeChipId.git, label: '未提交', title: '工作区里还没提交的改动（以 git 为准，连 CLI 用命令改的文件也算）', scope: ChangeScope.git),
  if (repo && branch != null)
    (
      id: ScopeChipId.branch,
      label: '对比分支',
      title: '这个分支和 ${branch.base} 分岔之后的改动（${branch.commits} 个提交，含还没提交的）',
      scope: ChangeScope.branch,
    ),
  (id: ScopeChipId.chat, label: '这段对话', title: '这段对话里 CLI 编辑过的文件', scope: ChangeScope.chat),
];

/// 「上一轮」那一格下面的前後切換：倒數第幾輪（不在清單裡時沒有）、是不是最後一輪、往前與往後一輪的提問（往後到了最後
/// 一輪是 'last'，跟著之後的新一輪走）。
typedef TurnSteps = ({int? fromEnd, bool latest, String? prev, String? next});

/// 往後到了最後一輪時 [TurnSteps.next] 寫的值。
const lastTurn = 'last';

/// 只在改過檔案的那幾輪之間跳（最後一輪與看著的那一輪沒改也算），寫的是倒數第幾輪。[rounds]：每一輪提問的 key，由舊到新
/// （turn_result.dart 的 roundPrompts）；[edited]：改過檔案的那幾輪；[last]：最後一輪；[current]：看著的那一輪。
TurnSteps turnSteps(List<String> rounds, Set<String> edited, String? last, String current) {
  final stops = rounds.where((prompt) => edited.contains(prompt) || prompt == last || prompt == current).toList();
  final at = stops.indexOf(current);
  final position = rounds.indexOf(current);
  final next = at >= 0 && at < stops.length - 1 ? stops[at + 1] : null;
  return (
    fromEnd: position < 0 ? null : rounds.length - position,
    latest: current == last,
    prev: at > 0 ? stops[at - 1] : null,
    next: next == null
        ? null
        : next == last
        ? lastTurn
        : next,
  );
}

// ── 分頁列的方向鍵（web/src/iconTabs.ts） ──

/// 分頁列的方向鍵（照 WAI-ARIA 分頁的做法）：左右鍵到前一個、後一個（頭尾接起來），Home、End 到第一個、最後一個。[at] 是
/// 現在選中的第幾個，[count] 是一共幾個；不是這幾個鍵（或一個分頁都沒有）傳回 null，照常處理。鍵名照網頁端的 KeyboardEvent.key。
int? tabStep(String key, int at, int count) {
  if (count <= 0) return null;
  return switch (key) {
    'ArrowLeft' => (at - 1 + count) % count,
    'ArrowRight' => (at + 1) % count,
    'Home' => 0,
    'End' => count - 1,
    _ => null,
  };
}
