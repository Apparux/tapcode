// 新会话頁的純邏輯（lib/logic/new_session.dart、lib/logic/worktree.dart）。worktree 名稱的兩項搬自
// web/src/worktree.test.ts（同一批案例、同樣的預期值）；其餘網頁端沒有單元測試，照 NewSession.tsx、HistoryList.tsx、
// DirectoryPicker.tsx 的寫法另加。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/new_session.dart';
import 'package:tap_code/logic/paths.dart' show executablePlaceholder, folderPlaceholder;
import 'package:tap_code/logic/worktree.dart';

Session session(String id, {String status = 'running', int? hiddenAt}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': '会话',
  'agent': 'claude',
  'createdAt': 0,
  'status': status,
  'hiddenAt': ?hiddenAt,
});

void main() {
  group('worktree 名称', () {
    test('和后端一样的规则', () {
      for (final name in ['wt-1016-a3f2', 'fix_login', 'v2.1', 'a' * 40]) {
        expect(worktreeNameProblem(name), isNull);
      }
      expect(worktreeNameProblem(''), '填写 worktree 名称');
      expect(worktreeNameProblem('a' * 41), contains('最多 40'));
      for (final name in ['-x', '.x', 'x.', 'x.lock', 'a..b', 'a/b', 'a b', '中文', '@{-1}']) {
        expect(worktreeNameProblem(name), contains('只能用'));
      }
    });

    test('预填 wt-月日-四位十六进位', () {
      expect(suggestWorktreeName(DateTime(2026, 10, 16), () => 0.64), 'wt-1016-a3d7');
      expect(suggestWorktreeName(DateTime(2026, 1, 3), () => 0), 'wt-0103-0000');
      expect(worktreeNameProblem(suggestWorktreeName()), isNull);
    });

    test('目录、分支与可以选的分支', () {
      expect(worktreeDir('wt-1'), '.tap-code/worktrees/wt-1');
      expect(worktreeBranch('wt-1'), 'tap/wt-1');
      final bases = WorktreeBases.fromJson({
        'repo': true,
        'commits': true,
        'branch': 'main',
        'branches': ['dev', 'main'],
      });
      expect(bases.usable, isTrue);
      expect(bases.choices, ['dev', 'main']);
      // 目前的分支不在清單裡（例如還沒有提交過的新分支）時放最前面。
      expect(
        WorktreeBases.fromJson({
          'repo': true,
          'commits': true,
          'branch': 'new',
          'branches': ['main'],
        }).choices,
        ['new', 'main'],
      );
      expect(WorktreeBases.fromJson({'repo': true, 'commits': false}).usable, isFalse);
      expect(WorktreeBases.fromJson({}).repo, isFalse);
    });
  });

  test('太长的路径只留最后两段', () {
    expect(shortPath('/srv/web-app'), '/srv/web-app');
    expect(shortPath('/var/tmp/tap-preview/flutter/projects/web-app'), '…/projects/web-app');
    expect(shortPath('/var/tmp/tap-preview/flutter/p', 48), '/var/tmp/tap-preview/flutter/p');
  });

  test('目录名与上一层', () {
    expect(basename('/srv/web-app/'), 'web-app');
    expect(basename('/srv/web-app'), 'web-app');
    expect(basename('/'), '/');
    expect(dirname('/srv/web-app'), '/srv');
    expect(dirname('/srv'), '/');
    expect(dirname('/srv/web-app///'), '/srv');
  });

  test('启动参数：接续对话的在前，手填的一行一个，新的 worktree 里不接续', () {
    expect(launchArgs(agent: 'claude', resume: true, extra: '', worktree: false), ['--continue']);
    expect(launchArgs(agent: 'codex', resume: true, extra: '--model o3\n\n  \n--search', worktree: false), [
      'resume',
      '--last',
      '--model o3',
      '--search',
    ]);
    expect(launchArgs(agent: 'claude', resume: true, extra: '', worktree: true), isEmpty);
    // 终端与加进来的 CLI 没有接续的参数。
    expect(launchArgs(agent: 'shell', resume: true, extra: '-l', worktree: false), ['-l']);
    expect(resumeArgs('claude', 'abc'), ['--resume', 'abc']);
    expect(resumeArgs('codex', 'abc'), ['resume', 'abc']);
    expect(resumeArgs('gemini', 'abc'), isEmpty);
  });

  test('新增项目：名称留空时用目录名，没选目录、没有名称时说明', () {
    expect(projectRequest(' /srv/site/ ', ''), (name: 'site', path: '/srv/site/'));
    expect(projectRequest('/srv/site', ' 官网 '), (name: '官网', path: '/srv/site'));
    expect(projectProblem('', ''), '先选择项目目录');
    expect(projectProblem('/srv/site', ''), isNull);
    expect(projectProblem('/srv/site', '  '), isNull);
  });

  test('开始会话的检查', () {
    final agents = [
      {'id': 'claude', 'available': true},
      {'id': 'codex', 'available': false},
    ];
    String? check({String project = 'p1', String agent = 'claude', bool worktree = false, String name = ''}) =>
        launchProblem(
          projectId: project,
          agent: agent,
          name: agent == 'codex' ? 'Codex' : 'Claude Code',
          agents: agents,
          worktree: worktree,
          worktreeName: name,
        );
    expect(check(), isNull);
    expect(check(project: ''), '先选择或添加一个项目');
    expect(check(agent: 'codex'), '执行机器上没有找到 Codex');
    expect(check(worktree: true), '填写 worktree 名称');
    expect(check(worktree: true, name: 'wt-1112-27b7'), isNull);
  });

  test('画面上的启动命令写什么程序', () {
    expect(executableOf('claude', {'executable': '/usr/local/bin/claude'}), 'claude');
    expect(executableOf('shell', {'executable': '/bin/bash'}), 'bash');
    expect(executableOf('shell', null), 'sh');
    expect(executableOf('gemini', {'executable': '/opt/bin/gemini'}), 'gemini');
    expect(executableOf('gemini', null), 'gemini');
    expect(commandLine('claude', ['--continue']), 'claude --continue');
    expect(commandLine('claude', const []), 'claude');
  });

  test('历史对话：只留这个 CLI 的，没写 agent 的当成这个 CLI 的', () {
    final items = historyItems({
      'items': [
        {'agentSessionId': 'a', 'cwd': '/srv/x', 'prompt': '修好登录', 'updatedAt': 5, 'size': 10},
        {'agent': 'codex', 'agentSessionId': 'b', 'cwd': '/srv/x', 'updatedAt': 4},
        {'agent': 'claude', 'agentSessionId': 'c', 'cwd': '/srv/y', 'title': '整理', 'prompt': '看看', 'updatedAt': 3},
        'not a map',
      ],
    }, 'claude');
    expect(items.map((item) => item.agentSessionId), ['a', 'c']);
    expect(items.first.agent, 'claude');
    expect(items.first.heading, '修好登录');
    expect(items.last.heading, '整理');
    expect(HistoryItem.fromJson({'agentSessionId': 'z', 'cwd': '/'}, 'claude').heading, '（没有标题）');
    expect(historyItems(null, 'claude'), isEmpty);
    expect(historyEmpty('Claude Code', project: true), '这个项目目录里还没有 Claude Code 的历史对话。');
    expect(historyEmpty('Codex', project: false), '还没有 Codex 的历史对话。');
  });

  test('开着的对话直接打开：隐藏的、已结束的不算', () {
    const item = HistoryItem(agent: 'claude', agentSessionId: 'a', cwd: '/srv/x', updatedAt: 0, tapSessionId: 's1');
    expect(runningSessionOf(item, [session('s1')])?.id, 's1');
    expect(runningSessionOf(item, [session('s1', status: 'exited')]), isNull);
    expect(runningSessionOf(item, [session('s1', hiddenAt: 5)]), isNull);
    expect(runningSessionOf(item, [session('s2')]), isNull);
  });

  test('输入路径时补全：读上一层，名称开头相符（不分大小写），不列正在输入的那一个，最多 8 个', () {
    expect(completionParent('/var/tmp/fl'), '/var/tmp');
    expect(completionParent('/var/tmp/'), '/var/tmp/');
    final listing = DirListing.fromJson({
      'path': '/var/tmp',
      'parent': '/var',
      'entries': [
        {'name': 'Flutter', 'path': '/var/tmp/Flutter'},
        {'name': 'flow', 'path': '/var/tmp/flow', 'git': true},
        {'name': 'other', 'path': '/var/tmp/other'},
        for (var i = 0; i < 10; i++) {'name': 'fx$i', 'path': '/var/tmp/fx$i'},
      ],
    });
    expect(completionsOf(listing, settled: '/var/tmp/fl', value: '/var/tmp/fl').map((entry) => entry.name), [
      'Flutter',
      'flow',
    ]);
    expect(completionsOf(listing, settled: '/var/tmp/flow', value: '/var/tmp/flow'), isEmpty);
    expect(completionsOf(listing, settled: '/var/tmp/', value: '/var/tmp/'), hasLength(8));
    expect(completionsOf(listing, settled: 'var', value: 'var'), isEmpty);
    expect(completionsOf(null, settled: '/var/tmp/fl', value: '/var/tmp/fl'), isEmpty);
    expect(listing.entries[1].git, isTrue);
    expect(listing.parent, '/var');
  });

  test('目录的建议：已经是项目的不列，最近用过的最多 6 个，Git 仓库最多 8 个且不重复', () {
    final suggestions = DirSuggestions.fromJson({
      'home': '/root',
      'recent': [
        for (var i = 0; i < 8; i++) {'path': '/r/$i', 'name': '$i', 'source': 'claude', 'lastUsed': i},
      ],
      'repos': [
        {'name': '1', 'path': '/r/1', 'git': true},
        for (var i = 0; i < 10; i++) {'name': 'g$i', 'path': '/g/$i', 'git': true},
      ],
    });
    final shown = suggestions.shown(['/r/0', '/g/0']);
    expect(shown.recent.map((item) => item.path), ['/r/1', '/r/2', '/r/3', '/r/4', '/r/5', '/r/6']);
    expect(shown.repos.map((item) => item.path), ['/g/1', '/g/2', '/g/3', '/g/4', '/g/5', '/g/6', '/g/7', '/g/8']);
    expect(suggestions.home, '/root');
    expect(suggestions.recent.first.lastUsed, 0);
  });

  test('路徑正規化、逐層麵包屑與新建資料夾名稱校驗', () {
    expect(normalizeDirPath('/'), '/');
    expect(normalizeDirPath('///'), '/');
    expect(normalizeDirPath('/home/me/code///'), '/home/me/code');
    expect(normalizeDirPath('   '), '');

    expect(pathBreadcrumbs('/'), [(label: '/', path: '/')]);
    expect(pathBreadcrumbs('/home/me/code/'), [
      (label: '/', path: '/'),
      (label: 'home', path: '/home'),
      (label: 'me', path: '/home/me'),
      (label: 'code', path: '/home/me/code'),
    ]);
    expect(pathBreadcrumbs('relative/path'), isEmpty);

    expect(newFolderNameProblem(''), '请输入名称');
    expect(newFolderNameProblem('   '), '请输入名称');
    expect(newFolderNameProblem('a/b'), '名称不能包含「/」');
    expect(newFolderNameProblem('.'), '名称无效');
    expect(newFolderNameProblem('..'), '名称无效');
    expect(newFolderNameProblem('my-app'), isNull);

    expect(middleEllipsis('/home/me/code', 20), '/home/me/code');
    expect(middleEllipsis('/home/me/very/long/path/mobile-sdk', 18), '/home/me…obile-sdk');
    expect(middleEllipsis('/a/b/c', 3), '…');
  });

  test('Windows 的路徑：磁碟根目錄、上一層、麵包屑、補全與磁碟清單', () {
    expect(isAbsolutePath(r'D:\code'), isTrue);
    expect(isAbsolutePath('D:/code'), isTrue);
    expect(isAbsolutePath(r'\\nas\share'), isTrue);
    expect(isAbsolutePath('D:code'), isFalse);
    expect(isAbsolutePath('relative'), isFalse);
    expect(isDriveRoot(r'D:\'), isTrue);
    expect(isDriveRoot('d:'), isTrue);
    expect(isDriveRoot(r'D:\code'), isFalse);
    expect(driveOf(r'd:\code'), 'D:');
    expect(folderPlaceholder('windows'), r'D:\path\to\folder');
    expect(folderPlaceholder('linux'), '/path/to/folder');
    expect(folderPlaceholder(null), '/path/to/folder');
    expect(
      executablePlaceholder('codex', current: r'C:\Users\demo\AppData\Roaming\npm\codex.cmd'),
      r'C:\path\to\codex.exe',
    );
    expect(executablePlaceholder('codex', current: '/usr/local/bin/codex'), '/path/to/codex');
    expect(fileNameOf(r'C:\Users\demo\bin\codex.exe'), 'codex.exe');
    expect(fileNameOf('/usr/local/bin/codex'), 'codex');
    expect(isHomeRelativePath(r'~\Desktop'), isTrue);
    expect(isHomeRelativePath('~/Desktop'), isTrue);
    expect(newFolderNameProblem(r'sub\dir'), r'名称不能包含「\」');
    expect(
      executableOf('shell', {'executable': r'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'}),
      'powershell.exe',
    );
    expect(driveOf('/home/me'), isNull);

    expect(normalizeDirPath(r'd:\code\site\'), r'D:\code\site');
    expect(normalizeDirPath('D:/code//site/'), r'D:\code\site');
    expect(normalizeDirPath('D:'), r'D:\');
    expect(normalizeDirPath(r'D:\\'), r'D:\');
    expect(basename(r'D:\code\site'), 'site');
    expect(basename(r'D:\'), r'D:\');
    expect(dirname(r'D:\code\site'), r'D:\code');
    expect(dirname(r'D:\code'), r'D:\');
    expect(dirname(r'D:\'), r'D:\');
    expect(joinPath(r'D:\', 'code'), r'D:\code');
    expect(joinPath(r'D:\code', 'site'), r'D:\code\site');
    expect(joinPath('/home/me', 'code'), '/home/me/code');
    expect(pathSeparator(r'C:\Users\me'), r'\');
    expect(shortPath(r'D:\Users\someone\projects\web\site', 20), r'…\web\site');

    expect(pathBreadcrumbs(r'D:\code\site'), [
      (label: 'D:', path: r'D:\'),
      (label: 'code', path: r'D:\code'),
      (label: 'site', path: r'D:\code\site'),
    ]);
    expect(pathBreadcrumbs(r'D:\'), [(label: 'D:', path: r'D:\')]);

    // 打到一半的 Windows 路徑也會補全：读上一层，以分隔符结尾时读它本身。
    expect(completionParent(r'D:\co'), r'D:\');
    expect(completionParent(r'D:\code\'), r'D:\code\');
    const siblings = DirListing(
      path: r'D:\',
      entries: [
        DirEntry(name: 'code', path: r'D:\code'),
        DirEntry(name: 'Games', path: r'D:\Games'),
      ],
      roots: [r'C:\', r'D:\'],
    );
    expect(completionsOf(siblings, settled: r'D:\co', value: r'D:\co').map((entry) => entry.path), [r'D:\code']);

    final listing = DirListing.fromJson({
      'path': r'C:\',
      'parent': null,
      'entries': const [],
      'truncated': false,
      'roots': [r'C:\', r'D:\', 3, ''],
    });
    expect(listing.roots, [r'C:\', r'D:\']);
    // 舊後端與 Linux、macOS 沒有 roots。
    expect(DirListing.fromJson({'path': '/', 'entries': const []}).roots, isEmpty);
  });

  test('DirSuggestions.shown 正規化尾斜線後排除已添加目錄', () {
    final suggestions = DirSuggestions.fromJson({
      'home': '/home/me',
      'recent': [
        {'path': '/home/me/web-app/', 'name': 'web-app', 'source': 'claude', 'lastUsed': 10},
        {'path': '/home/me/notes', 'name': 'notes', 'source': 'codex', 'lastUsed': 5},
      ],
      'repos': [
        {'name': 'notes', 'path': '/home/me/notes/', 'git': true},
        {'name': 'api', 'path': '/home/me/api', 'git': true},
      ],
    });
    final shown = suggestions.shown(['/home/me/web-app']);
    expect(shown.recent.map((item) => item.name), ['notes']);
    expect(shown.repos.map((item) => item.name), ['api']);
  });
}
