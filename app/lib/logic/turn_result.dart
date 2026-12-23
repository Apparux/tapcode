// 一輪做完的交付卡要的證據：從對話紀錄整理這一輪實際跑了什麼，不靠 AI 自己說「測試通過」。對應 web/src/turnResult.ts，
// 逐行搬過來；測試在 test/logic/turn_result_test.dart（搬自 web/src/turnResult.test.ts）。
// 測試看 CLI 真的執行過的測試命令與它記下的結果（退出碼、耗時、輸出結尾的統計）；改了哪些檔案看編輯工具；提交看
// git commit 的輸出。沒跑過測試就是「未验证」，不會顯示通過。
//
// 跟網頁端的對照：
// - 網頁端寫 `?:` 的欄位這裡是可為空的，null 就是網頁端的 undefined；TestRun.ok 的 null 是「還沒有結果」（網頁端也是 null）。
// - 小的值（統計、改過的檔案、提交）是 record，比的是內容，測試照網頁端的 toEqual 直接比。
// - JS 的 `||`、`if (x)` 把空字串與 0 當成沒有：照樣寫成 isNotEmpty、!= 0。
// - isTestCommand、backgrounded 在 away.dart，summaryPath 在 files.dart（各自對應網頁端的檔案）。
import 'away.dart';
import 'files.dart';
import 'transcript.dart';

/// 這一輪跑的一次測試命令。
class TestRun {
  TestRun({
    required this.key,
    required this.item,
    required this.command,
    required this.suite,
    required this.ok,
    this.code,
    this.ms,
    this.at,
    this.counts,
    this.failures,
  });

  /// 那一步的 key 與它所在的那一組步驟（捲過去看用）。
  final String key;
  final String item;

  /// 命令的第一行（顯示用）。
  final String command;

  /// 屬於哪一套測試（見 suiteOf，照完整的命令算）。
  final String suite;

  /// 結果：通過、失敗；還沒有結果（還在跑）是 null。
  final bool? ok;

  /// 退出碼：成功是 0；失敗時 Claude Code 寫在輸出開頭（「Exit code 1」），Codex 不知道。
  final int? code;

  /// 從呼叫到有結果花了多久（兩邊都有時刻才算）。
  final int? ms;
  final int? at;

  /// 輸出結尾的統計（vitest、jest、cargo test、pytest、playwright 認得出來的）。
  final TestCounts? counts;

  /// 沒通過時，輸出裡最像失敗原因的幾行（「带上失败的测试继续」帶上）。
  final List<String>? failures;

  /// 背景跑的測試照結束通知補上結果，其他照舊。
  TestRun withOk(bool ok) => TestRun(
    key: key,
    item: item,
    command: command,
    suite: suite,
    ok: ok,
    code: code,
    ms: ms,
    at: at,
    counts: counts,
    failures: failures,
  );
}

typedef TestCounts = ({int passed, int failed, int total});

typedef TurnCommit = ({String hash, String subject, String item});

typedef TurnFile = ({String path, int added, int removed});

class TurnResult {
  TurnResult({required this.prompt, required this.text, this.at});

  /// 這一輪提問的 key（一輪的識別）。
  final String prompt;
  final String text;
  final int? at;

  /// 有收尾列：這一輪做完了。
  bool finished = false;
  int? ms;
  double? cost;

  /// 這一輪最後的回答（純文字的開頭）。
  String? reply;
  List<TurnFile> files = [];
  final List<TestRun> tests = [];
  final List<TurnCommit> commits = [];
}

/// 這一輪的測試結論：測試照命令分成一套一套，每一套看它最後一次跑的結果（先失敗、重跑通過就是
/// 修好了）；只要有一套最後還是失敗就是未通過，不會因為別套通過了就顯示通過。沒跑過是未驗證。
enum TestStatus { pass, fail, running, none }

const testLabel = <TestStatus, String>{
  TestStatus.pass: '通过',
  TestStatus.fail: '未通过',
  TestStatus.running: '运行中',
  TestStatus.none: '未验证',
};

/// 同一套測試：同一個測試命令跑的幾次。
class TestSuite {
  TestSuite({required this.key, required this.runs, required this.last, required this.status});

  final String key;
  final List<TestRun> runs;
  TestRun last;

  /// 不會是 none。
  TestStatus status;

  /// 後面又整套跑過（範圍更大的命令，例如只跑 date 之後跑了全部）：這一套照那一次算，不另外計。
  String? covered;
}

final _separators = RegExp(r'&&|;|\n');
final _redirect = RegExp(r'\s+\d?>>?\s*&?\S+');
final _assignments = RegExp(r'^(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)+');
final _timeout = RegExp(r'^timeout\s+\S+\s+');
final _outputFlags = RegExp(
  r'\s(?:-q|-v+|--quiet|--verbose|--silent|--no-color|--color(?:=\S+)?|--reporter(?:=|\s+)\S+)(?=\s|$)',
);
final _spaces = RegExp(r'\s+');

/// 同一套測試的識別：去掉不影響跑哪些測試的部分——前面的 cd、環境變數與 timeout，後面的管線
/// （| tail）與重導向（2>&1）。同一行接了好幾個命令時只留測試命令。跑的範圍不同（例如只跑一個檔案）
/// 算另一套：整套失敗後只重跑一部分通過，整套還是算失敗。
String suiteOf(String command) {
  final parts = command.split(_separators).map((part) => part.trim()).where((part) => part.isNotEmpty).toList();
  final tests = parts.where(isTestCommand).toList();
  return (tests.isNotEmpty ? tests : parts)
      .map(
        (part) => part
            .split('||')[0]
            .split('|')[0]
            .replaceAll(_redirect, '')
            .replaceFirst(_assignments, '')
            .replaceFirst(_timeout, '')
            // 只影響輸出的參數不算另一套。
            .replaceAll(_outputFlags, '')
            .replaceAll(_spaces, ' ')
            .trim(),
      )
      .join(' && ');
}

/// 一套測試最後一次的結果與位置（latestBySuite 的值）。
class _Latest {
  _Latest(this.ok, this.at);

  final bool? ok;
  final int at;
  String? covered;
}

/// 每一套最後一次的結果與位置；後面又跑了範圍更大的同一個命令（前綴）時，這一套算被它蓋過。
Map<String, _Latest> _latestBySuite(List<({String suite, bool? ok})> runs) {
  // Dart 的 Map 跟 JS 的 Map 一樣照第一次放進去的順序；同一個鍵再放只換值、不換位置。
  final latest = <String, _Latest>{};
  for (final (at, run) in runs.indexed) {
    latest[run.suite] = _Latest(run.ok, at);
  }
  for (final MapEntry(:key, value: entry) in latest.entries) {
    for (final MapEntry(key: other, value: broader) in latest.entries) {
      if (other != key && key.startsWith('$other ') && broader.at > entry.at) entry.covered = other;
    }
  }
  return latest;
}

List<({String suite, bool? ok})> _keys(List<TestRun> tests) => [
  for (final run in tests) (suite: run.suite, ok: run.ok),
];

/// 照測試命令分組，照第一次出現的順序。
List<TestSuite> testSuites(List<TestRun> tests) {
  final suites = <String, TestSuite>{};
  for (final run in tests) {
    final key = run.suite;
    final status = run.ok == null ? TestStatus.running : (run.ok! ? TestStatus.pass : TestStatus.fail);
    final suite = suites[key];
    if (suite != null) {
      suite.runs.add(run);
      suite.last = run;
      suite.status = status;
    } else {
      suites[key] = TestSuite(key: key, runs: [run], last: run, status: status);
    }
  }
  for (final MapEntry(:key, value: entry) in _latestBySuite(_keys(tests)).entries) {
    if (entry.covered != null) suites[key]!.covered = entry.covered;
  }
  return [...suites.values];
}

TestStatus _statusOf(List<({String suite, bool? ok})> tests) {
  final results = [
    for (final entry in _latestBySuite(tests).values)
      if (entry.covered == null) entry.ok,
  ];
  if (results.isEmpty) return TestStatus.none;
  if (results.contains(false)) return TestStatus.fail;
  if (results.contains(null)) return TestStatus.running;
  return TestStatus.pass;
}

TestStatus testStatus(List<TestRun> tests) => _statusOf(_keys(tests));

/// 開始新一輪的項目：斜杠命令，或不是工作中插入的提問（同 railPrompts）。
bool _startsRound(List<Item> items, int index) {
  final item = items[index];
  if (item is CommandItem) return true;
  return item is UserItem && item.queued != true && !insertedAt(items, index);
}

/// 對話裡每一輪提問的 key，由舊到新（交付卡前後切換用）。
List<String> roundPrompts(List<Item> items) => [
  for (var index = 0; index < items.length; index++)
    if (items[index] is UserItem && _startsRound(items, index)) items[index].key,
];

/// 最後一輪做完的提問（交付卡預設看它）；還在做的那一輪不算，除非只有它。
String? latestFinished(List<Item> items) {
  String? last;
  for (final item in items) {
    if (item is TurnItem && (item.prompt ?? '').isNotEmpty) last = item.prompt;
  }
  if (last != null) return last;
  final prompts = roundPrompts(items);
  return prompts.isEmpty ? null : prompts.last;
}

final _exitCode = RegExp(r'^\s*Exit code (\d+)');

/// 退出碼：成功是 0；失敗時看輸出開頭的「Exit code N」（Claude Code 的寫法）。
int? exitCode(ToolStep step) {
  final result = step.result;
  if (result == null) return null;
  if (result.ok) return 0;
  final match = _exitCode.firstMatch(result.text ?? '');
  return match == null ? null : int.parse(match[1]!);
}

int _number(String? value) => value == null ? 0 : int.parse(value);

final _counters = <({RegExp pattern, TestCounts Function(RegExpMatch match) read})>[
  // vitest：「Tests  408 passed (408)」「Tests  2 failed | 406 passed (408)」
  (
    pattern: RegExp(r'Tests\s+(?:(\d+) failed \| )?(\d+) passed(?: \| \d+ \w+)* \((\d+)\)'),
    read: (match) => (failed: _number(match[1]), passed: _number(match[2]), total: _number(match[3])),
  ),
  // jest：「Tests:       1 failed, 11 passed, 12 total」
  (
    pattern: RegExp(r'Tests:\s+(?:(\d+) failed, )?(?:\d+ \w+, )*(\d+) passed, (\d+) total'),
    read: (match) => (failed: _number(match[1]), passed: _number(match[2]), total: _number(match[3])),
  ),
  // pytest：「==== 2 failed, 10 passed in 0.12s ====」「==== 10 passed in 0.12s ====」
  (
    pattern: RegExp(r'=+ (?:(\d+) failed, )?(\d+) passed(?:, \d+ \w+)* in [\d.]+s'),
    read: (match) {
      final failed = _number(match[1]);
      final passed = _number(match[2]);
      return (failed: failed, passed: passed, total: failed + passed);
    },
  ),
];

final _cargo = RegExp(r'test result: \w+\. (\d+) passed; (\d+) failed');
final _playwrightPassed = RegExp(r'^\s*(\d+) passed \(', multiLine: true);
final _playwrightFailed = RegExp(r'^\s*(\d+) failed$', multiLine: true);

/// 輸出結尾的測試統計；認不出來時是 null（只看退出碼）。
TestCounts? testCounts(String? text) {
  if (text == null || text.isEmpty) return null;
  // cargo test：每個測試執行檔一行「test result: ok. 248 passed; 0 failed; …」，加起來。
  final cargo = _cargo.allMatches(text).toList();
  if (cargo.isNotEmpty) {
    final passed = cargo.fold(0, (sum, match) => sum + _number(match[1]));
    final failed = cargo.fold(0, (sum, match) => sum + _number(match[2]));
    return (passed: passed, failed: failed, total: passed + failed);
  }
  for (final (:pattern, :read) in _counters) {
    final matches = pattern.allMatches(text);
    if (matches.isNotEmpty) return read(matches.last);
  }
  // playwright：「12 passed (3.2s)」「1 failed」
  final passed = _playwrightPassed.allMatches(text).lastOrNull;
  if (passed != null) {
    final failed = _playwrightFailed.allMatches(text).lastOrNull;
    final count = _number(passed[1]) + _number(failed?[1]);
    return (passed: _number(passed[1]), failed: _number(failed?[1]), total: count);
  }
  return null;
}

final _exitLine = RegExp(r'^Exit code \d+$');
final _failureLine = RegExp(r'(^FAIL\b|[✕×✗]|\bfailed\b|panicked|\bError\b|AssertionError)');

/// 失敗的測試輸出裡最像失敗原因的幾行：FAIL、✕、failed、panicked、Error…（最多三行、每行不太長）。
List<String> failureLines(String? text, [int limit = 3]) {
  if (text == null || text.isEmpty) return [];
  return text
      .split('\n')
      .map((line) => line.trim())
      .where((line) => !_exitLine.hasMatch(line) && _failureLine.hasMatch(line))
      .take(limit)
      .map((line) => line.length > 160 ? '${line.substring(0, 157)}…' : line)
      .toList();
}

/// 「带上失败的测试继续」放進輸入卡的那段話：每一套最後還是失敗的測試寫上命令、退出碼與失敗的那幾行，
/// 還沒確認的完成條件也列上，最後一行是「请接着修复：」讓你接著寫（你看過再送）。
String reviseDraft(TurnResult result, List<String> open) {
  final lines = <String>[];
  // 每一套最後還是失敗的測試：命令、退出碼與失敗的那幾行。
  for (final suite in testSuites(result.tests)) {
    final last = suite.last;
    if (last.ok != false || suite.covered != null) continue;
    lines.add('这一轮最后一次测试没有通过：${last.command}${last.code != null ? '（退出码 ${last.code}）' : ''}');
    for (final line in last.failures ?? const <String>[]) {
      lines.add('  $line');
    }
  }
  if (open.isNotEmpty) lines.add('还没确认的完成条件：${open.join('；')}');
  lines.add('请接着修复：');
  return lines.join('\n');
}

final _commit = RegExp(r'\[[^\]\s]+(?: \([^)]*\))? ([0-9a-f]{7,40})\] (.+)');

/// git commit 的輸出：「[main 1a2b3c4] 修正登入頁」。
({String hash, String subject})? commitOf(String? text) {
  final match = text == null ? null : _commit.firstMatch(text);
  return match == null ? null : (hash: match[1]!, subject: match[2]!.trim());
}

final _gitCommit = RegExp(r'\bgit\s+(?:-\S+\s+)*commit\b');

/// Bash 這一步跑的命令：有完整的命令（detail）用它，沒有用摘要。
String _commandOf(ToolStep step) => (step.detail ?? '').isNotEmpty ? step.detail! : step.summary;

/// 一輪的交付證據：從這一輪的提問到下一輪開始（或它的收尾列）。找不到那則提問時是 null。
TurnResult? turnResult(List<Item> items, String prompt) {
  final start = items.indexWhere((item) => item.key == prompt);
  final head = start < 0 ? null : items[start];
  if (head is! UserItem) return null;
  final result = TurnResult(prompt: prompt, text: head.text, at: head.at);
  final files = <String, TurnFile>{};
  final background = <(int, ToolStep)>[];
  for (var index = start + 1; index < items.length; index++) {
    final item = items[index];
    if (_startsRound(items, index)) break;
    if (item is AssistantItem) result.reply = item.text;
    if (item is TurnItem && item.prompt == prompt) {
      result.finished = true;
      result.ms = item.ms;
      result.cost = item.cost;
      break;
    }
    if (item is! StepsItem) continue;
    for (final step in item.steps) {
      if (step is! ToolStep) continue;
      final stepResult = step.result;
      if (editTools.contains(step.name)) {
        if (stepResult == null || !stepResult.ok) continue;
        final path = summaryPath(step.summary);
        if (path.isEmpty) continue;
        final file = files[path] ?? (path: path, added: 0, removed: 0);
        files[path] = (
          path: path,
          added: file.added + (stepResult.added ?? 0),
          removed: file.removed + (stepResult.removed ?? 0),
        );
        continue;
      }
      if (step.name != 'Bash') continue;
      final command = _commandOf(step);
      if (isTestCommand(command)) {
        if (backgrounded(stepResult)) background.add((result.tests.length, step));
        final done = stepResult?.at;
        final ms = done != null && step.at != null && done > step.at! ? done - step.at! : null;
        result.tests.add(
          TestRun(
            key: step.key,
            item: item.key,
            command: step.summary,
            suite: suiteOf(command),
            ok: stepResult != null && !backgrounded(stepResult) ? stepResult.ok : null,
            code: exitCode(step),
            ms: ms,
            at: step.at,
            counts: testCounts(stepResult?.text),
            failures: stepResult != null && !stepResult.ok ? failureLines(stepResult.text) : null,
          ),
        );
      } else if (_gitCommit.hasMatch(command) && stepResult != null && stepResult.ok) {
        final commit = commitOf(stepResult.text);
        if (commit != null) result.commits.add((hash: commit.hash, subject: commit.subject, item: item.key));
      }
    }
  }
  result.files = [...files.values];
  if (background.isNotEmpty) {
    final ends = backgroundEnds(items);
    for (final (at, step) in background) {
      final ok = ends[step.key];
      if (ok != null) result.tests[at] = result.tests[at].withOk(ok);
    }
  }
  return result;
}

/// 收尾列上方的成果摘要要的：這一輪改了幾個檔案、測試結論與統計（跟交付卡同一套算法）。
class RoundOutcome {
  const RoundOutcome({
    required this.files,
    required this.added,
    required this.removed,
    required this.tests,
    required this.suites,
    required this.failing,
    this.counts,
  });

  final int files;
  final int added;
  final int removed;
  final TestStatus tests;

  /// 算數的幾套測試（後面整套跑過蓋掉的不算）、其中最後還是失敗的幾套。
  final int suites;
  final int failing;

  /// 只有一套測試時，它最後一次的統計。
  final TestCounts? counts;
}

/// 這一輪的成果：從收尾列往回找到它的提問為止，改了哪些檔案（編輯工具成功的）、跑了哪些測試。
/// 收尾列出現時這一輪已經做完，只有背景跑的測試要等結束通知（可能隔了幾輪才到）；[ends] 是算好的
/// backgroundEnds，沒給時用到才算。
RoundOutcome roundOutcome(List<Item> items, int footer, String prompt, {Map<String, bool>? ends}) {
  final runs = <({String suite, bool? ok, TestCounts? counts})>[];
  final files = <String>{};
  var added = 0;
  var removed = 0;
  for (var index = footer - 1; index >= 0; index--) {
    final item = items[index];
    if (item.key == prompt) break;
    if (item is! StepsItem) continue;
    for (var at = item.steps.length - 1; at >= 0; at--) {
      final step = item.steps[at];
      if (step is! ToolStep) continue;
      final result = step.result;
      if (editTools.contains(step.name)) {
        final path = result != null && result.ok ? summaryPath(step.summary) : '';
        if (path.isEmpty) continue;
        files.add(path);
        added += result?.added ?? 0;
        removed += result?.removed ?? 0;
        continue;
      }
      if (step.name != 'Bash') continue;
      final command = _commandOf(step);
      if (isTestCommand(command)) {
        final ok = result == null
            ? null
            : !backgrounded(result)
            ? result.ok
            : (ends ??= backgroundEnds(items))[step.key];
        runs.insert(0, (suite: suiteOf(command), ok: ok, counts: testCounts(result?.text)));
      }
    }
  }
  final keys = [for (final run in runs) (suite: run.suite, ok: run.ok)];
  final counted = [
    for (final entry in _latestBySuite(keys).values)
      if (entry.covered == null) entry,
  ];
  final only = counted.length == 1 ? counted.first : null;
  return RoundOutcome(
    files: files.length,
    added: added,
    removed: removed,
    tests: _statusOf(keys),
    suites: counted.length,
    failing: counted.where((entry) => entry.ok == false).length,
    counts: only != null ? runs[only.at].counts : null,
  );
}

/// 收尾列上的小標示：這一輪的測試結論（同 testStatus，照測試命令分套；從收尾列往回找到它的提問
/// 為止；沒跑過是未驗證）。
TestStatus footerTestStatus(List<Item> items, int footer, String prompt) => roundOutcome(items, footer, prompt).tests;
