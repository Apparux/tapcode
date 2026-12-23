// 搬自 web/src/worktree.test.ts 的「worktree 状态」「worktree 请求」：同一批案例、同樣的預期值（名稱的規則與預填的名稱
// 在 test/logic/new_session_test.dart）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/worktree.dart';

const worktree = Worktree(
  name: 'wt-1016-a3f2',
  path: '/srv/app/.tap-code/worktrees/wt-1016-a3f2',
  branch: 'tap/wt-1016-a3f2',
  base: 'main',
  baseCommit: 'abc',
);

const _keep = Object();

/// 預設的狀態，換掉其中幾項（`ahead`、`behind`、`mainBranch` 給 null 是「沒有」）。
WorktreeStatus status({
  Object? ahead = 2,
  Object? behind = 0,
  bool merged = false,
  int changes = 0,
  Object? mainBranch = _keep,
}) => WorktreeStatus(
  head: worktree.branch,
  ahead: ahead as int?,
  behind: behind as int?,
  merged: merged,
  changes: changes,
  mainBranch: identical(mainBranch, _keep) ? 'main' : mainBranch as String?,
);

Session _session(Map<String, Object?>? tree) =>
    Session.fromJson({'id': 's', 'projectId': 'p', 'title': 't', 'agent': 'claude', 'createdAt': 1, 'worktree': ?tree});

void main() {
  group('worktree 状态', () {
    test('删掉的 worktree 不算', () {
      final tree = {'name': 'wt', 'path': '/x', 'branch': 'tap/wt', 'base': 'main', 'baseCommit': 'abc'};
      expect(liveWorktree(_session(tree))?.name, 'wt');
      expect(liveWorktree(_session({...tree, 'removedAt': 5})), isNull);
      expect(liveWorktree(_session(null)), isNull);
    });

    test('和 base 比较的一句话', () {
      expect(compareText(status(), 'main'), '领先 main 2 个提交');
      expect(compareText(status(behind: 3), 'main'), '领先 main 2 个提交，main 有 3 个新提交');
      expect(compareText(status(ahead: 0), 'main'), '和 main 一样');
      expect(compareText(status(merged: true), 'main'), '改动已经都在 main 里');
      expect(compareText(status(ahead: null, behind: null), 'main'), contains('不在了'));
    });

    test('合并前先说清楚为什么不能合并', () {
      expect(mergeBlocker(status(), worktree), isNull);
      expect(mergeBlocker(status(mainBranch: 'dev'), worktree), contains('现在在 dev 分支上'));
      expect(mergeBlocker(status(mainBranch: null), worktree), contains('不在任何分支上'));
      expect(mergeBlocker(status(ahead: 0), worktree), contains('还没有新的提交'));
      expect(mergeBlocker(status(ahead: 0, changes: 2), worktree), contains('改动还没提交'));
      // 先提交再合併：提交之後就有新的提交（合併過的分支又有新改動也一樣）。
      expect(mergeBlocker(status(ahead: 0, changes: 2), worktree, true), isNull);
      expect(mergeBlocker(status(merged: true, changes: 1), worktree, true), isNull);
      expect(mergeBlocker(status(ahead: 0), worktree, true), contains('还没有新的提交'));
      expect(mergeBlocker(status(mainBranch: 'dev', changes: 2), worktree, true), contains('现在在 dev 分支上'));
      // 刚开的 worktree 也算「已经在 base 里」，但先说还没有提交。
      expect(mergeBlocker(status(ahead: 0, merged: true), worktree), contains('还没有新的提交'));
      expect(mergeBlocker(status(merged: true), worktree), contains('已经都在 main 里'));
    });
  });

  group('worktree 请求', () {
    test('删除只带开着的选项', () {
      expect(removeQuery(), '');
      expect(removeQuery(force: true), '?force=1');
      expect(removeQuery(deleteBranch: true, forceBranch: true), '?deleteBranch=1&forceBranch=1');
      // 不删分支时不会带上强制删除分支。
      expect(removeQuery(forceBranch: true), '');
    });

    test('冲突时给 agent 的话列出文件', () {
      expect(conflictPrompt('main', ['a.txt', 'b.txt']), '从 main 合并时有冲突（a.txt、b.txt）。请解决这些冲突，确认能正常运行后提交这次合并。');
      final many = [for (var index = 0; index < 10; index++) 'f$index'];
      expect(conflictPrompt('main', many), contains('等 10 个文件'));
    });

    // 網頁端寫在 worktreeApi.merge 裡：空白的不帶。
    test('合併的請求內容：只帶填了的提交信息', () {
      expect(mergeBody(MergeMode.merge), {'mode': 'merge'});
      expect(mergeBody(MergeMode.squash, message: ' 修好登录 ', commit: '  '), {'mode': 'squash', 'message': '修好登录'});
      expect(mergeBody(MergeMode.merge, commit: '改动'), {'mode': 'merge', 'commit': '改动'});
    });

    test('失敗時的 code 與檔案；列出前幾個檔案', () {
      final failure = worktreeFailure({
        'error': 'x',
        'code': 'conflict',
        'files': ['a', 'b'],
      });
      expect(failure.code, 'conflict');
      expect(failure.files, ['a', 'b']);
      expect(worktreeFailure(null).code, isNull);
      expect(fileList(['a', 'b']), 'a、b');
      expect(fileList(['a', 'b', 'c', 'd', 'e']), 'a、b、c、d 等 5 个文件');
    });
  });
}
