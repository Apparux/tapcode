// worktree 的確認畫面（lib/pages/worktree_sheets.dart）：淺色、深色的截圖跟網頁端量的 worktree 情境比（app/tool/spec/pages.mjs
// 的 WORKTREE、WORKTREE_STATUS，同一份資料：KIND=merge、KIND=remove、KIND=sync FAIL=conflict），合併、同步、刪除照假的
// 後端收到的請求比。
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/worktree.dart';
import 'package:tap_code/pages/worktree_sheets.dart';

import 'golden_tones.dart';
import 'pages_fakes.dart';

const _tree = {
  'name': 'wt-1112-a3f2',
  'path': '/var/tmp/tap-preview/flutter-pages/p/.tap-code/worktrees/wt-1112-a3f2',
  'branch': 'tap/wt-1112-a3f2',
  'base': 'main',
  'baseCommit': 'abc1234',
};

Map<String, Object?> _status([Map<String, Object?> patch = const {}]) => {
  'exists': true,
  'head': 'tap/wt-1112-a3f2',
  'ahead': 2,
  'behind': 1,
  'merged': false,
  'changes': 3,
  'merging': false,
  'conflicts': <String>[],
  'mainBranch': 'main',
  'mainChanges': 0,
  'running': true,
  ...patch,
};

const _conflict = ApiError('合并有冲突', 409, {
  'error': '合并有冲突',
  'code': 'conflict',
  'files': ['src/app.ts', 'src/login/form.tsx'],
});

PagesApi worktreeApi({Map<String, Object?> status = const {}, Object? merge, Object? sync, Object? remove}) =>
    PagesApi({
      'GET /sessions/s1/worktree': (uri, body) => _status(status),
      'POST /sessions/s1/worktree/merge': (uri, body) => merge ?? {'commit': 'f00ba47', 'commits': 3, 'mode': 'merge'},
      'POST /sessions/s1/worktree/sync': (uri, body) => sync ?? {'commits': 1, 'conflicts': <String>[]},
      'DELETE /sessions/s1/worktree': (uri, body) => remove ?? {'branchDeleted': true},
      'POST /sessions/s1/terminate': (uri, body) => <String, Object?>{},
    });

Future<PagesWorkspace> openWorktree(
  WidgetTester tester,
  PagesApi api,
  WorktreeKind kind, {
  Brightness brightness = Brightness.light,
  Map<String, Object?> session = const {},
}) async {
  final workspace = PagesWorkspace(
    api,
    sessions: [
      pagesSession('s1', {'worktree': _tree, ...session}),
    ],
  );
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Opener(
        open: (context) => showWorktreeSheet(context, workspace: workspace, sessionId: 's1', kind: kind),
      ),
      brightness,
    ),
  );
  await tester.pumpAndSettle();
  return workspace;
}

/// 提示 8 秒後自己收起：等它走完，不留計時器。
Future<void> toastGone(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 9));
  await tester.pumpAndSettle();
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('合并回 main（${brightness.name}）', (tester) async {
      await openWorktree(tester, worktreeApi(), WorktreeKind.merge, brightness: brightness);
      expect(find.text('合并回 main'), findsOneWidget);
      expect(find.text('领先 main 2 个提交，main 有 1 个新提交；worktree 里有 3 个没提交的改动'), findsOneWidget);
      expect(find.text('用下面的提交信息提交，再一起合并'), findsOneWidget);
      expect(find.text('git merge --no-ff：在 main 上加一个合并提交，3 个提交都保留'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/worktree_merge_${brightness.name}.png'));
    });

    testWidgets('删除 worktree：CLI 還在跑（${brightness.name}）', (tester) async {
      await openWorktree(tester, worktreeApi(), WorktreeKind.remove, brightness: brightness);
      expect(find.text('CLI 还在运行，删除前要先结束它（也会结束这一轮的工作）。'), findsOneWidget);
      expect(find.text('还有 2 个提交没合并到 main'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/worktree_remove_${brightness.name}.png'));
    });

    testWidgets('从 main 同步：有衝突（${brightness.name}）', (tester) async {
      await openWorktree(tester, worktreeApi(sync: _conflict), WorktreeKind.sync, brightness: brightness);
      await tester.tap(named('同步 1 个提交'));
      await tester.pumpAndSettle();
      expect(find.text('src/login/form.tsx'), findsOneWidget);
      expect(named('知道了'), findsOneWidget);
      expect(named('同步 1 个提交'), findsNothing);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/worktree_sync_${brightness.name}.png'));
    });
  }

  testWidgets('合併：先提交再合併，成功後收起、提示帶「删除 worktree…」', (tester) async {
    final api = worktreeApi();
    await openWorktree(tester, api, WorktreeKind.merge);
    await tester.tap(named('提交并合并到 main'));
    await tester.pumpAndSettle();
    expect(api.sent('POST', '/sessions/s1/worktree/merge').single.$3, {'mode': 'merge', 'commit': '跑一下测试，看看哪里有问题'});
    expect(find.byType(WorktreeSheet), findsNothing);
    expect(find.text('已合并到 main（f00ba47）'), findsOneWidget);
    // 接著刪除：打開刪除的確認畫面。
    await tester.tap(named('删除 worktree…'));
    await tester.pumpAndSettle();
    expect(find.text('已合并到 main（f00ba47）'), findsNothing);
    expect(find.text('同时删除分支 tap/wt-1112-a3f2'), findsOneWidget);
    await toastGone(tester);
  });

  testWidgets('壓縮合併只寫一個提交信息；不先提交時提醒沒提交的不會合併', (tester) async {
    final api = worktreeApi();
    await openWorktree(tester, api, WorktreeKind.merge);
    await tester.tap(named('压缩合并'));
    await tester.pumpAndSettle();
    // 先提交的與壓縮合併的共用一欄。
    expect(named('提交信息'), findsOneWidget);
    await tester.enterText(find.byType(EditableText), ' 修好登录页 ');
    await tester.pump();
    await tester.tap(named('提交并合并到 main'));
    await tester.pumpAndSettle();
    expect(api.sent('POST', '/sessions/s1/worktree/merge').single.$3, {
      'mode': 'squash',
      'message': '修好登录页',
      'commit': '修好登录页',
    });
    await toastGone(tester);

    await tester.pumpWidget(const SizedBox());
    await openWorktree(tester, worktreeApi(), WorktreeKind.merge);
    await tester.tap(named('先提交 worktree 里 3 个没提交的改动'));
    await tester.pumpAndSettle();
    expect(named('提交信息'), findsNothing);
    expect(find.textContaining('这些不会合并进去'), findsOneWidget);
    expect(named('合并到 main'), findsOneWidget);
  });

  testWidgets('合併有衝突：列出檔案、複製給 agent 的話；不能合併時寫原因、按不下', (tester) async {
    final api = worktreeApi(merge: _conflict);
    await openWorktree(tester, api, WorktreeKind.merge);
    await tester.tap(named('提交并合并到 main'));
    await tester.pumpAndSettle();
    expect(find.textContaining('合并有冲突，已经还原，main 没有改动。'), findsOneWidget);
    expect(find.text('src/app.ts'), findsOneWidget);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.ensureVisible(named('复制给 agent 的话'));
    await tester.pumpAndSettle();
    await tester.tap(named('复制给 agent 的话'));
    await tester.pumpAndSettle();
    expect(named('已复制，贴进对话就行'), findsOneWidget);
    expect(copied, '从 main 合并时有冲突（src/app.ts、src/login/form.tsx）。请解决这些冲突，确认能正常运行后提交这次合并。');
    // 失敗後重新讀狀態。
    expect(api.sent('GET', '/sessions/s1/worktree').length, 2);

    await tester.pumpWidget(const SizedBox());
    final blocked = worktreeApi(status: {'mainBranch': 'dev'});
    await openWorktree(tester, blocked, WorktreeKind.merge);
    expect(find.text('主工作目录现在在 dev 分支上：先在主工作目录切换到 main 再合并'), findsOneWidget);
    expect(named('合并（保留提交）'), findsNothing);
    await tester.tap(named('提交并合并到 main'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(blocked.sent('POST', '/sessions/s1/worktree/merge'), isEmpty);
  });

  testWidgets('同步：成功後提示；沒有新提交時按不下', (tester) async {
    final api = worktreeApi();
    await openWorktree(tester, api, WorktreeKind.sync);
    expect(find.textContaining('碰到 main 改过的文件时会拒绝，先提交再同步。'), findsOneWidget);
    await tester.tap(named('同步 1 个提交'));
    await tester.pumpAndSettle();
    expect(api.sent('POST', '/sessions/s1/worktree/sync'), hasLength(1));
    expect(find.text('已从 main 同步 1 个提交'), findsOneWidget);
    await toastGone(tester);

    await tester.pumpWidget(const SizedBox());
    final latest = worktreeApi(status: {'behind': 0, 'changes': 0});
    await openWorktree(tester, latest, WorktreeKind.sync);
    await tester.tap(named('已经是最新'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(latest.sent('POST', '/sessions/s1/worktree/sync'), isEmpty);
  });

  testWidgets('刪除：CLI 在跑時先結束；勾了才刪，只帶開著的選項', (tester) async {
    final running = worktreeApi();
    await openWorktree(tester, running, WorktreeKind.remove);
    await tester.tap(named('结束 CLI'));
    await tester.pumpAndSettle();
    expect(running.sent('POST', '/sessions/s1/terminate'), hasLength(1));

    await tester.pumpWidget(const SizedBox());
    final api = worktreeApi(status: {'running': false});
    final workspace = await openWorktree(tester, api, WorktreeKind.remove, session: {'status': 'exited'});
    expect(named('结束 CLI'), findsNothing);
    await tester.pump(const Duration(seconds: 1));
    // 還有沒提交的改動：沒勾「丢弃」時按不下。
    await tester.tap(named('删除 worktree').last, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(api.sent('DELETE', '/sessions/s1/worktree'), isEmpty);
    await tester.tap(named('丢弃 3 个没提交的改动'));
    await tester.tap(named('同时删除分支 tap/wt-1112-a3f2'));
    await tester.pumpAndSettle();
    // 分支還有沒合併的提交：要再確認一次。
    expect(find.text('git branch -D；这 2 个提交会丢失'), findsOneWidget);
    await tester.tap(named('删除 worktree 和分支'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(api.sent('DELETE', '/sessions/s1/worktree'), isEmpty);
    await tester.tap(named('确定删除没合并的提交'));
    await tester.pumpAndSettle();
    await tester.tap(named('删除 worktree 和分支'));
    await tester.pumpAndSettle();
    expect(
      api.sent('DELETE', '/sessions/s1/worktree').single.$2,
      '/sessions/s1/worktree?force=1&deleteBranch=1&forceBranch=1',
    );
    expect(find.text('已删除 worktree wt-1112-a3f2 和分支 tap/wt-1112-a3f2'), findsOneWidget);
    expect(find.byType(WorktreeSheet), findsNothing);
    expect(workspace.session('s1'), isNotNull);
    await toastGone(tester);
  });

  testWidgets('讀不到狀態寫原因；worktree 在別處刪掉了，畫面自己收起', (tester) async {
    final api = PagesApi({'GET /sessions/s1/worktree': (uri, body) => const ApiError('不是 git 仓库', 400)});
    final workspace = await openWorktree(tester, api, WorktreeKind.sync);
    expect(find.text('不是 git 仓库'), findsOneWidget);
    workspace.put([
      pagesSession('s1', {
        'worktree': {..._tree, 'removedAt': 5},
      }),
    ]);
    await tester.pumpAndSettle();
    expect(find.byType(WorktreeSheet), findsNothing);
  });
}
