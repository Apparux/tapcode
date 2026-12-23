// 交叉審查：請另一個 CLI（Claude Code 與 Codex 互審）唯讀地看一個會話的改動，照固定的格式一條一條寫出意見。審查的會話
// 記著審查哪一個（`reviewOf`，見 server sessions.rs）：在它的目錄裡開、掛在它底下。頁面把意見讀出來，變成那個會話「改动」
// 裡的行內評論（diff_comments.dart），再一鍵交回原會話修。對應 web/src/crossReview.ts 的純函式與 ReviewSheet.tsx 的
// scopeOf；跟著會話清單與對話紀錄的那幾個（useReviewOutcome、useApplyFindings、useReviewMark、markSent）在
// lib/state/review_outcomes.dart。測試在 test/logic/cross_review_test.dart（搬自 crossReview.test.ts）。
import '../api/models.dart' show Session;
import '../cli/index.dart';
import 'agent_kinds.dart' show agentNameOf, canReview;
import 'aside.dart' show answerText;
import 'diff_comments.dart' show CommentDraft;
import 'format.dart' show RowStatus, RowTone;
import 'session_list.dart' show latestOf;
import 'worktree.dart' show liveWorktree;

/// 審查用哪個 CLI：另一個接好的 CLI（Claude Code ↔ Codex）找得到就用它，不然用同一個。
String? reviewerFor(String agent, List<String> available) {
  final usable = [
    for (final id in available)
      if (canReview(id)) id,
  ];
  if (cliOf(agent) != null) {
    final other = usable.where((id) => id != agent).firstOrNull;
    if (other != null) return other;
  }
  if (usable.contains(agent)) return agent;
  return usable.firstOrNull;
}

/// 只讀的參數（寫在 CLI 的適配器裡）：Claude Code 不給改檔案的工具；Codex 用唯讀沙盒、不問。
List<String> reviewArgs(String agent) => cliOf(agent)?.reviewArgs ?? const [];

/// 審查的範圍：在 worktree 裡的是這個分支與 base 比（含沒提交的），其他的是還沒提交的改動。
typedef ReviewScope = ({String? base, String? branch});

/// 被審查的會話要看的範圍（ReviewSheet.tsx 的 scopeOf）。
ReviewScope scopeOf(Session session) {
  final worktree = liveWorktree(session);
  return worktree != null ? (base: worktree.base, branch: worktree.branch) : (base: null, branch: null);
}

bool _branched(ReviewScope scope) => (scope.base ?? '').isNotEmpty && (scope.branch ?? '').isNotEmpty;

String scopeText(ReviewScope scope) =>
    _branched(scope) ? '分支 ${scope.branch} 相对 ${scope.base} 的改动（包括还没提交的）' : '工作区里还没提交的改动';

/// 交給審查的 CLI 的那句話：看什麼、找什麼、照什麼格式寫（頁面照格式讀出意見）。
String reviewPrompt(ReviewScope scope, [String focus = '']) {
  final look = _branched(scope)
      ? '`git diff ${scope.base}...HEAD`（已经提交的）、`git diff HEAD`（还没提交的）和 `git status`（新文件）'
      : '`git diff HEAD` 和 `git status`（新文件）';
  return [
    '请审查${scopeText(scope)}。只读，不要修改任何文件，也不要提交。',
    '- 先看改了什么：$look，需要时读相关的文件。',
    '- 找真正会出问题的地方：逻辑错误、边界情况、并发、安全、数据丢失、漏掉的测试；不挑代码风格。',
    if (focus.trim().isNotEmpty) '- 重点看：${focus.trim()}',
    '- 每条意见写一行，格式：`- [严重] 路径:行号 — 问题，怎么改`。严重程度只用严重、一般、建议；路径从仓库根目录算起，行号是改动后的。',
    '- 最后一行写「共 N 条意见」；没有问题就只写「没有发现问题」。',
  ].join('\n');
}

/// 意見的嚴重程度（照這個順序排：嚴重的在前）。
const severities = ['严重', '一般', '建议'];

/// 一條意見；[line] 沒寫時是整個檔案（或整體）的意見。
class Finding {
  const Finding({required this.severity, required this.path, this.line, required this.note});

  final String severity;
  final String path;
  final int? line;
  final String note;

  @override
  bool operator ==(Object other) =>
      other is Finding && other.severity == severity && other.path == path && other.line == line && other.note == note;

  @override
  int get hashCode => Object.hash(severity, path, line, note);

  @override
  String toString() => 'Finding($severity, $path, $line, $note)';
}

// 「- [严重] web/src/App.tsx:120 — 問題」：前面的記號、粗體、反引號、全形括號與冒號都容許；檔案後面的行號可以省略（整個
// 檔案的意見），範圍（120-130）取開頭那一行。
final _finding = RegExp(
  r'^\s*(?:[-*•]|\d+[.)、])?\s*[\[【]\s*(严重|一般|建议)\s*[\]】]\s*([^\s:：]+?)(?:[:：](\d+)(?:\s*[-–~]\s*\d+)?)?(?:\s*[—–]+\s*|\s+-{1,2}\s+|\s*[:：]\s*)(\S.*?)\s*$',
);

/// 審查寫的那段話裡的意見；`clean` 是說了「没有发现问题」。
({List<Finding> findings, bool clean}) readReview(String text) {
  final findings = <Finding>[];
  final seen = <String>{};
  for (final raw in text.split('\n')) {
    final match = _finding.firstMatch(raw.replaceAll(RegExp(r'\*\*|`'), ''));
    if (match == null) continue;
    final line = match.group(3);
    final finding = Finding(
      severity: match.group(1)!,
      path: match.group(2)!.replaceFirst(RegExp(r'^\./'), ''),
      line: line == null ? null : int.parse(line),
      note: match.group(4)!,
    );
    if (!seen.add('${finding.path}:${finding.line ?? ''}:${finding.note}')) continue;
    findings.add(finding);
  }
  return (findings: findings, clean: findings.isEmpty && RegExp('没有发现问题|沒有發現問題').hasMatch(text));
}

/// 最後一輪說的話（審查的結論）：最後一則你的訊息之後，CLI 說的全部（對話紀錄的事件，後端的 JSON）。
String reviewText(List<Object?> events) => answerText(events);

/// 這個會話最近的一次審查（恢復過的照接替的找）；沒有時是 null。
Session? latestReview(List<Session> sessions, String id) {
  Session? latest;
  for (final session in sessions) {
    if (session.reviewOf != id || session.hiddenAt != null) continue;
    final current = latestOf(sessions, session.id) ?? session;
    if (current.hiddenAt != null) continue;
    if (latest == null || current.createdAt > latest.createdAt) latest = current;
  }
  return latest;
}

/// 意見照嚴重程度排：嚴重的在前，同一級照原本的順序。
List<Finding> bySeverity(List<Finding> findings) {
  final indexed = [for (final (index, finding) in findings.indexed) (index, finding)];
  indexed.sort((a, b) {
    final order = severities.indexOf(a.$2.severity) - severities.indexOf(b.$2.severity);
    return order != 0 ? order : a.$1 - b.$1;
  });
  return [for (final (_, finding) in indexed) finding];
}

/// 一句話：「3 条意见（严重 1）」「没有发现问题」。
String findingsText(List<Finding> findings, bool clean) {
  if (findings.isEmpty) return clean ? '没有发现问题' : '没有按格式写出意见';
  final serious = findings.where((finding) => finding.severity == '严重').length;
  return '${findings.length} 条意见${serious > 0 ? '（严重 $serious）' : ''}';
}

String _place(Finding finding) => finding.line != null ? '${finding.path}:${finding.line}' : finding.path;

/// 交回原會話修的那句話（[reviewer] 是審查的 CLI）。
String fixPrompt(List<Finding> findings, String reviewer, ReviewScope scope) => [
  '请按下面的审查意见修改（${agentNameOf(reviewer)} 审查了${scopeText(scope)}）：',
  for (final (index, finding) in bySeverity(findings).indexed)
    '${index + 1}. [${finding.severity}] ${_place(finding)} — ${finding.note}',
  '不认同的意见说明理由；改完跑一下相关的测试。',
].join('\n');

/// 變成「改动」裡的行內評論（有行號的才掛得上去）：那一行的內容不知道，照行號掛（見 anchorComments）。[by] 寫是誰審查的。
List<CommentDraft> findingComments(List<Finding> findings, String by) => [
  for (final finding in findings)
    if (finding.line != null)
      (
        id: null,
        path: finding.path,
        line: finding.line!,
        removed: false,
        code: '',
        note: '【${finding.severity}】${finding.note}',
        by: by,
      ),
];

/// 審查做完了沒有：CLI 空下來（做過事）、或已經結束。
bool reviewDone(Session review) {
  if (review.status != 'running') return true;
  final cli = review.cli;
  return cli?.state == 'idle' &&
      !review.queue.any((item) => item.state != 'failed') &&
      (cli?.step != null || cli?.workedMs != null);
}

/// 評論上寫的「是誰審查的」。
String reviewLabel(Session review, [List<Map<String, dynamic>> agents = const []]) =>
    '${agentNameOf(review.agent, agents)} 审查';

/// 意見處理到哪裡（這台裝置）：放進評論了、交回去修了（web/src/storage.ts 的 ReviewMark）。
enum ReviewMark { applied, sent }

/// 讀審查結果讀到哪裡：還在讀、讀不到、讀到了。
typedef ReviewOutcome = ({bool loading, bool failed, List<Finding> findings, bool clean});

/// 審查做到哪裡、結論是什麼（DispatchDock.tsx 的 useVerdict，送出那一段在畫面那一層）：還在做時照會話的狀態寫；做完了
/// 讀它寫的意見，有意見、還沒交回去時 [fix] 是 true（給「交给它修」）。[outcome] 是 null 時還沒開始讀（當成正在讀）。
({RowTone tone, String text, int count, bool fix})? verdictOf(
  Session? review, {
  required RowStatus working,
  ReviewOutcome? outcome,
  ReviewMark? mark,
}) {
  if (review == null) return null;
  if (!reviewDone(review)) return (tone: working.tone, text: working.text, count: 0, fix: false);
  if (outcome == null || outcome.loading) return (tone: RowTone.idle, text: '正在读审查结果…', count: 0, fix: false);
  if (outcome.failed) return (tone: RowTone.idle, text: '读不到审查结果', count: 0, fix: false);
  final list = outcome.findings;
  final summary = findingsText(list, outcome.clean);
  final sent = mark == ReviewMark.sent;
  return (
    tone: list.isNotEmpty
        ? (sent ? RowTone.done : RowTone.attention)
        : outcome.clean
        ? RowTone.done
        : RowTone.idle,
    text: sent ? '$summary · 已交回去修' : summary,
    count: list.length,
    fix: list.isNotEmpty && !sent && review.reviewOf != null,
  );
}
