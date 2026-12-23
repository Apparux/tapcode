// git.dart 讀後端的 git 狀態（server/src/git 的 GET /sessions/{id}/git）與合計增刪行數（另外加的；JSON 是測試後端那個專案
// 量到的樣子），最後一組是網頁端 git.test.ts 的提交圖分支膠囊（compactRefs）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/git.dart';

void main() {
  test('讀後端的 git 狀態：分支、改動的檔案、領先落後', () {
    final status = GitStatus.fromJson({
      'repo': true,
      'branch': 'main',
      'ahead': 0,
      'behind': 0,
      'files': [
        {'path': 'src/login.ts', 'kind': 'modified', 'added': 2, 'removed': 1, 'binary': false},
        {'path': 'src/token.ts', 'kind': 'untracked', 'added': 1, 'removed': 0, 'binary': false},
      ],
      'truncated': false,
      'head': '8fcee0d98a754dcbf4f9650aca74a0c316912968',
    });
    expect([status.repo, status.branch, status.ahead, status.behind, status.operation], [true, 'main', 0, 0, null]);
    expect(status.files.map((file) => file.kind).toList(), ['modified', 'untracked']);
    expect(totals(status.files), (added: 3, removed: 1));
    expect(shortHash(status.head!), '8fcee0d');
  });

  test('不是倉庫；合併停在一半、變基的進度', () {
    final plain = GitStatus.fromJson({'repo': false, 'ahead': 0, 'behind': 0, 'files': [], 'truncated': false});
    expect([plain.repo, plain.branch, plain.files], [false, null, isEmpty]);
    expect(totals(plain.files), (added: 0, removed: 0));
    final rebase = GitStatus.fromJson({
      'repo': true,
      'head': 'abc',
      'ahead': 2,
      'behind': 1,
      'files': [],
      'truncated': false,
      'operation': {
        'kind': 'rebase',
        'subject': 'feature',
        'step': [2, 5],
      },
    });
    expect(
      [rebase.branch, rebase.operation?.kind, rebase.operation?.subject, rebase.operation?.step],
      [null, 'rebase', 'feature', (2, 5)],
    );
    expect(shortHash('abc'), 'abc');
  });

  // 搬自 web/src/git.test.ts：同一批案例、同樣的預期值。
  group('提交上的分支膠囊', () {
    test('本地分支和遠端同名分支在同一個提交上時合成一個，目前的分支排最前', () {
      const refs = [
        RefLabel(name: 'origin/main', kind: 'remote'),
        RefLabel(name: 'v1.0', kind: 'tag'),
        RefLabel(name: 'feat', kind: 'local'),
        RefLabel(name: 'main', kind: 'local', current: true),
        RefLabel(name: 'origin/feat', kind: 'remote'),
        RefLabel(name: 'upstream/other', kind: 'remote'),
      ];
      expect(compactRefs(refs), const [
        RefLabel(name: 'main', kind: 'local', current: true, synced: 'origin/main'),
        RefLabel(name: 'feat', kind: 'local', synced: 'origin/feat'),
        RefLabel(name: 'upstream/other', kind: 'remote'),
        RefLabel(name: 'v1.0', kind: 'tag'),
      ]);
    });

    test('只有遠端分支時照樣列出', () {
      expect(compactRefs(const [RefLabel(name: 'origin/x', kind: 'remote')]), const [
        RefLabel(name: 'origin/x', kind: 'remote'),
      ]);
    });
  });

  group('GitHub Actions 狀態、用時與提交來源說明', () {
    test('PullInfo 與 Check 解析提交來源、領先落後與時間欄位', () {
      final info = PullInfo.fromJson({
        'available': true,
        'branch': 'main',
        'base': 'main',
        'commit': 'e6947c7eff0d36e7f51860331da657a39c66759c',
        'commitSource': 'upstream',
        'upstream': 'origin/main',
        'ahead': 5,
        'behind': 0,
        'checks': [
          {
            'name': 'release',
            'state': 'pass',
            'url': 'https://github.com/o/r/actions/runs/1',
            'createdAt': '2026-12-03T08:00:00Z',
            'startedAt': '2026-12-03T08:00:05Z',
            'updatedAt': '2026-12-03T08:02:20Z',
          },
          {
            'name': 'release-macos',
            'state': 'pending',
            'url': 'https://github.com/o/r/actions/runs/2',
            'createdAt': '2026-12-03T08:02:25Z',
            'startedAt': '2026-12-03T08:02:30Z',
          },
          {
            'name': 'release-ios',
            'state': 'pending',
            'queued': true,
            'url': 'https://github.com/o/r/actions/runs/3',
            'createdAt': '2026-12-03T08:02:26Z',
          },
          {
            'name': 'release-app-macos',
            'state': 'fail',
            'createdAt': '2026-12-03T08:00:00Z',
            'startedAt': '2026-12-03T08:00:00Z',
            'updatedAt': '2026-12-03T09:05:00Z',
          },
          {'name': 'docs', 'state': 'skip'},
        ],
      });
      expect(info.commitSource, 'upstream');
      expect(info.upstream, 'origin/main');
      expect((info.ahead, info.behind), (5, 0));
      expect(info.waitingForRuns, false);
      expect(checkTally(info.checks), (pass: 1, fail: 1, pending: 1, queued: 1, skip: 1));
      expect(info.checks[0].isActive, false);
      expect(info.checks[1].isActive, true);
      expect(info.checks[2].state, 'pending');
      expect(info.checks[2].queued, true);
      expect(info.checks[2].displayState, 'queued');
      expect(info.checks[2].isActive, true);
      expect(checkStateLabel('pass'), '通过');
      expect(checkStateLabel('fail'), '失败');
      expect(checkStateLabel('pending'), '进行中');
      expect(checkStateLabel('pending', queued: true), '排队');
      expect(checkStateLabel('skip'), '略过');

      final now = DateTime.utc(2026, 12, 3, 8, 3, 15);
      expect(checkDurationText(info.checks[0], now: now), '2 分 15 秒');
      expect(checkDurationText(info.checks[1], now: now), '45 秒');
      expect(checkDurationText(info.checks[2], now: now), isNull);
      expect(checkDurationText(info.checks[3], now: now), '1 小时 5 分');
      expect(checkDurationText(info.checks[4], now: now), isNull);

      expect(actionsCommitNote(info), '已推送的最新提交 e6947c7e · 本机领先 5 个提交，尚未推送');

      final waiting = PullInfo.fromJson({
        'available': true,
        'branch': 'main',
        'base': 'main',
        'commit': 'aaaa1111bbbb2222',
        'commitSource': 'head',
        'upstream': 'origin/main',
        'ahead': 0,
        'behind': 0,
        'waitingForRuns': true,
        'checks': <Object>[],
      });
      expect(waiting.waitingForRuns, true);
      expect(waiting.checks, isEmpty);
    });

    test('actionsCommitNote 涵蓋落後、同時領先落後與本機 HEAD', () {
      const both = PullInfo(available: true, commit: '1234567890abcdef', commitSource: 'upstream', ahead: 3, behind: 2);
      expect(actionsCommitNote(both), '已推送的最新提交 12345678 · 本机领先 3 个提交、落后 2 个提交');

      const behindOnly = PullInfo(available: true, commit: '1234567890abcdef', commitSource: 'upstream', behind: 2);
      expect(actionsCommitNote(behindOnly), '已推送的最新提交 12345678 · 本机落后 2 个提交');

      const syncedHead = PullInfo(available: true, commit: 'abcdef123456', commitSource: 'head');
      expect(actionsCommitNote(syncedHead), '当前提交 abcdef12');
    });
  });
}
