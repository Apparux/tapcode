// 搬自 web/src/crossReview.test.ts：同一批案例、同樣的預期值；另加 DispatchDock.tsx 的 useVerdict（verdictOf）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/cross_review.dart';
import 'package:tap_code/logic/format.dart' show RowTone;

Session make(String id, [Map<String, Object?> patch = const {}]) => Session.fromJson({
  'id': id,
  'projectId': 'p',
  'title': id,
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': 1,
  'status': 'running',
  'exitCode': null,
  ...patch,
});

void main() {
  group('交叉審查', () {
    test('asks the other CLI, read-only', () {
      expect(reviewerFor('claude', ['claude', 'codex']), 'codex');
      expect(reviewerFor('codex', ['claude', 'codex']), 'claude');
      // 另一個不在：用同一個。
      expect(reviewerFor('claude', ['claude']), 'claude');
      expect(reviewerFor('shell', ['codex']), 'codex');
      expect(reviewArgs('codex'), ['--sandbox', 'read-only', '--ask-for-approval', 'never']);
      final claude = reviewArgs('claude');
      expect(claude[claude.indexOf('--disallowedTools') + 1], contains('Edit'));
      expect(claude[claude.indexOf('--allowedTools') + 1], contains('Bash(git diff:*)'));
    });

    test('says what to look at and how to write it', () {
      final branch = reviewPrompt((base: 'main', branch: 'tap/task-1'), '并发');
      expect(branch, contains('分支 tap/task-1 相对 main 的改动'));
      expect(branch, contains('git diff main...HEAD'));
      expect(branch, contains('重点看：并发'));
      expect(branch, contains('- [严重] 路径:行号 — 问题，怎么改'));
      final local = reviewPrompt((base: null, branch: null));
      expect(local, contains('工作区里还没提交的改动'));
      expect(local, isNot(contains('重点看')));
    });

    // ReviewSheet.tsx 的 scopeOf：在 worktree 裡的是分支與 base 比，其他是還沒提交的改動。
    test('審查的範圍照會話在不在 worktree 裡', () {
      Session session(Map<String, Object?>? tree) => Session.fromJson({
        'id': 's',
        'projectId': 'p',
        'title': 't',
        'agent': 'claude',
        'createdAt': 1,
        'worktree': ?tree,
      });
      expect(scopeOf(session({'name': 'wt', 'path': '/x', 'branch': 'tap/wt', 'base': 'main', 'baseCommit': 'a'})), (
        base: 'main',
        branch: 'tap/wt',
      ));
      expect(scopeOf(session(null)), (base: null, branch: null));
    });

    test('reads findings written in the format, tolerating markdown and full-width marks', () {
      final text = [
        '看完了，有几个问题：',
        '- [严重] web/src/App.tsx:120 — 关掉面板时没有清掉计时器，会一直跑',
        '- **[一般]** `server/src/use-thing.rs:12-18` — 错误被吞掉了',
        '2. 【建议】README.md：补上新的命令',
        '- [严重] web/src/App.tsx:120 — 关掉面板时没有清掉计时器，会一直跑',
        '- [普通] a.ts:1 — 不认得的级别不算',
        '共 3 条意见',
      ].join('\n');
      final (:findings, :clean) = readReview(text);
      expect(clean, false);
      expect(findings, const [
        Finding(severity: '严重', path: 'web/src/App.tsx', line: 120, note: '关掉面板时没有清掉计时器，会一直跑'),
        Finding(severity: '一般', path: 'server/src/use-thing.rs', line: 12, note: '错误被吞掉了'),
        Finding(severity: '建议', path: 'README.md', note: '补上新的命令'),
      ]);
      expect(findingsText(findings, clean), '3 条意见（严重 1）');
      final none = readReview('看过了。\n没有发现问题');
      expect(none.findings, isEmpty);
      expect(none.clean, true);
      expect(findingsText([], true), '没有发现问题');
      expect(findingsText([], false), '没有按格式写出意见');
    });

    test('takes what was said after the last message', () {
      final events = <Object?>[
        {'kind': 'user', 'uuid': 'u1', 'text': '请审查…'},
        {'kind': 'assistant', 'uuid': 'a1', 'text': '先看一下改动。'},
        {'kind': 'tool', 'uuid': 't1', 'id': 't', 'name': 'Bash', 'summary': 'git diff'},
        {'kind': 'assistant', 'uuid': 'a2', 'text': '- [一般] a.ts:3 — x'},
      ];
      expect(reviewText(events), '先看一下改动。\n- [一般] a.ts:3 — x');
      expect(
        reviewText([
          ...events,
          {'kind': 'user', 'uuid': 'u2', 'text': '再看看'},
        ]),
        '',
      );
    });

    test('finds the latest review of a session, following restores', () {
      final first = make('r1', {'reviewOf': 't', 'createdAt': 2, 'status': 'exited'});
      final resumed = make('r1b', {'reviewOf': 't', 'replaces': 'r1', 'createdAt': 5});
      final hidden = make('r2', {'reviewOf': 't', 'createdAt': 9, 'hiddenAt': 10});
      final other = make('r3', {'reviewOf': 'x', 'createdAt': 12});
      expect(latestReview([first, resumed, hidden, other], 't')?.id, 'r1b');
      expect(latestReview([other], 't'), isNull);
    });

    test('hands the findings back as a fix request and as line comments', () {
      final findings = readReview('- [建议] b.ts:9 — 改个名字\n- [严重] a.ts:3 — 会丢数据\n- [一般] README.md — 补说明').findings;
      final prompt = fixPrompt(findings, 'codex', (base: 'main', branch: 'tap/x'));
      expect(prompt.split('\n'), [
        '请按下面的审查意见修改（Codex 审查了分支 tap/x 相对 main 的改动（包括还没提交的））：',
        '1. [严重] a.ts:3 — 会丢数据',
        '2. [一般] README.md — 补说明',
        '3. [建议] b.ts:9 — 改个名字',
        '不认同的意见说明理由；改完跑一下相关的测试。',
      ]);
      // 有行號的才變成行內評論。
      expect(findingComments(findings, 'Codex 审查'), [
        (id: null, path: 'b.ts', line: 9, removed: false, code: '', note: '【建议】改个名字', by: 'Codex 审查'),
        (id: null, path: 'a.ts', line: 3, removed: false, code: '', note: '【严重】会丢数据', by: 'Codex 审查'),
      ]);
    });

    // DispatchDock.tsx 的 useVerdict：還在做照會話的狀態；做完了照讀到的意見與這台記的處理到哪裡。
    test('審查的結論：還在做、正在讀、讀不到、有意見、交回去了', () {
      const working = (tone: RowTone.busy, text: '工作中 · 1 分钟');
      final busy = make('r', {
        'reviewOf': 't',
        'cli': {'state': 'busy', 'since': 1},
      });
      expect(verdictOf(null, working: working), isNull);
      expect(verdictOf(busy, working: working), (tone: RowTone.busy, text: '工作中 · 1 分钟', count: 0, fix: false));
      final done = make('r', {'reviewOf': 't', 'status': 'exited'});
      expect(verdictOf(done, working: working)?.text, '正在读审查结果…');
      expect(
        verdictOf(
          done,
          working: working,
          outcome: (loading: false, failed: true, findings: const [], clean: false),
        )?.text,
        '读不到审查结果',
      );
      final read = readReview('- [严重] a.ts:3 — 会丢数据\n- [建议] b.ts — 改名');
      final outcome = (loading: false, failed: false, findings: read.findings, clean: read.clean);
      expect(verdictOf(done, working: working, outcome: outcome), (
        tone: RowTone.attention,
        text: '2 条意见（严重 1）',
        count: 2,
        fix: true,
      ));
      expect(verdictOf(done, working: working, outcome: outcome, mark: ReviewMark.sent), (
        tone: RowTone.done,
        text: '2 条意见（严重 1） · 已交回去修',
        count: 2,
        fix: false,
      ));
      final clean = (loading: false, failed: false, findings: const <Finding>[], clean: true);
      expect(verdictOf(done, working: working, outcome: clean), (
        tone: RowTone.done,
        text: '没有发现问题',
        count: 0,
        fix: false,
      ));
    });
  });
}
