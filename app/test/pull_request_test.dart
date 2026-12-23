// 右側欄「Git」的 GitHub Actions 區塊與 PullLoader 元件測試：
// 涵蓋五種工作流程狀態、耗時計算、「本机领先」提交說明、點擊外連與分頁未開時不輪詢。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/git.dart';
import 'package:tap_code/pages/session/pull_request.dart';
import 'package:tap_code/state/git_feed.dart';
import 'package:tap_code/state/git_runner.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'pages_fakes.dart' show PagesApi, PagesSpace;

Widget _wrap(Widget child, {required double width, bool touch = false, Brightness brightness = Brightness.light}) =>
    MediaQuery(
      data: MediaQueryData(size: Size(width, 844), platformBrightness: brightness),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: TapThemeScope(
          brightness: brightness,
          child: UiScale(
            touch: touch,
            child: SizedBox(width: width, child: child),
          ),
        ),
      ),
    );

void main() {
  testWidgets('顯示 GitHub Actions 五種狀態、用時、本機領先說明並支援點擊開啟連結與收合', (tester) async {
    final space = PagesSpace(PagesApi({}));
    final runner = GitRunner(space, 's1', null);
    addTearDown(runner.dispose);
    final opened = <String>[];
    final now = DateTime.utc(2026, 12, 3, 8, 3, 15);
    const info = PullInfo(
      available: true,
      branch: 'main',
      base: 'main',
      commit: 'e6947c7eff0d36e7f51860331da657a39c66759c',
      commitSource: 'upstream',
      upstream: 'origin/main',
      ahead: 5,
      behind: 0,
      checks: [
        Check(
          name: 'release',
          state: 'pass',
          url: 'https://github.com/o/tap-code/actions/runs/1',
          startedAt: '2026-12-03T08:00:05Z',
          updatedAt: '2026-12-03T08:02:20Z',
        ),
        Check(
          name: 'release-macos',
          state: 'pending',
          url: 'https://github.com/o/tap-code/actions/runs/2',
          startedAt: '2026-12-03T08:02:30Z',
        ),
        Check(
          name: 'release-ios',
          state: 'pending',
          queued: true,
          url: 'https://github.com/o/tap-code/actions/runs/3',
          createdAt: '2026-12-03T08:02:40Z',
        ),
        Check(
          name: 'release-app-macos',
          state: 'fail',
          url: 'https://github.com/o/tap-code/actions/runs/4',
          startedAt: '2026-12-03T08:00:00Z',
          updatedAt: '2026-12-03T08:01:05Z',
        ),
        Check(name: 'docs-check', state: 'skip'),
      ],
    );
    const status = GitStatus(repo: true, branch: 'main', upstream: 'origin/main', ahead: 5);

    for (final caseSize in [(width: 360.0, touch: false), (width: 390.0, touch: true)]) {
      opened.clear();
      await tester.pumpWidget(
        _wrap(
          PullStrip(info: info, status: status, runner: runner, onReload: () {}, onLink: opened.add, now: now),
          width: caseSize.width,
          touch: caseSize.touch,
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('GitHub Actions'), findsOneWidget);
      expect(find.textContaining('已推送的最新提交 e6947c7e · 本机领先 5 个提交，尚未推送', findRichText: true), findsOneWidget);
      expect(find.text('release'), findsOneWidget);
      expect(find.text('release-macos'), findsOneWidget);
      expect(find.text('release-ios'), findsOneWidget);
      expect(find.text('release-app-macos'), findsOneWidget);
      expect(find.text('docs-check'), findsOneWidget);
      expect(find.text('通过'), findsOneWidget);
      expect(find.text('进行中'), findsOneWidget);
      expect(find.text('排队'), findsOneWidget);
      expect(find.text('失败'), findsOneWidget);
      expect(find.text('略过'), findsOneWidget);
      expect(find.textContaining('成功'), findsNothing);
      expect(find.text('2 分 15 秒'), findsOneWidget);
      expect(find.text('45 秒'), findsOneWidget);
      expect(find.text('1 分 5 秒'), findsOneWidget);

      await tester.tap(find.text('release'));
      await tester.pump();
      expect(opened, ['https://github.com/o/tap-code/actions/runs/1']);

      // 點標題列可收起與再展開清單。
      await tester.tap(find.text('GitHub Actions'));
      await tester.pump();
      expect(find.text('release'), findsNothing);
      await tester.tap(find.text('GitHub Actions'));
      await tester.pump();
      expect(find.text('release'), findsOneWidget);
    }
  });

  testWidgets('PullLoader 分頁未開時不請求，有進行中或排隊時 30 秒重讀且卸載即停', (tester) async {
    var calls = 0;
    final api = PagesApi({
      'GET /sessions/s1/git/pr': (_, _) {
        calls++;
        return {
          'available': true,
          'branch': 'main',
          'base': 'main',
          'commit': 'e6947c7e',
          'commitSource': 'upstream',
          'upstream': 'origin/main',
          'ahead': 2,
          'behind': 0,
          'checks': [
            {
              'name': 'release-ios',
              'state': calls == 1 ? 'pending' : 'pass',
              'queued': calls == 1,
              'url': 'https://github.com/o/tap-code/actions/runs/3',
            },
          ],
        };
      },
    });
    final space = PagesSpace(api);

    // enabled: false 時不發送任何請求。
    await tester.pumpWidget(
      _wrap(
        PullLoader(
          space: space,
          session: 's1',
          git: null,
          enabled: false,
          builder: (_, info, _) => Text(info == null ? 'none' : 'loaded'),
        ),
        width: 360,
      ),
    );
    await tester.pump();
    expect(calls, 0);
    expect(find.text('none'), findsOneWidget);

    // 打開後立刻讀一次，因為是 queued，30 秒後再讀一次；第二次變為 pass 後不再輪詢。
    await tester.pumpWidget(
      _wrap(
        PullLoader(
          space: space,
          session: 's1',
          git: null,
          enabled: true,
          builder: (_, info, _) => Text(info?.checks.firstOrNull?.displayState ?? 'empty'),
        ),
        width: 360,
      ),
    );
    await tester.pump();
    expect(calls, 1);
    expect(find.text('queued'), findsOneWidget);

    await tester.pump(const Duration(seconds: 30));
    await tester.pump();
    expect(calls, 2);
    expect(find.text('pass'), findsOneWidget);

    await tester.pump(const Duration(seconds: 60));
    expect(calls, 2);
  });

  testWidgets('推送後 checks 為空且 waitingForRuns 為 true 時每 15 秒重試，保留上一筆紀錄並於建立後切換', (tester) async {
    var phase = 0;
    var calls = 0;
    final api = PagesApi({
      'GET /sessions/s1/git/pr': (_, _) {
        calls++;
        if (phase == 0) {
          return {
            'available': true,
            'branch': 'main',
            'base': 'main',
            'commit': 'e6947c7e0000',
            'commitSource': 'upstream',
            'upstream': 'origin/main',
            'ahead': 1,
            'behind': 0,
            'checks': [
              {'name': 'release', 'state': 'pass', 'url': 'https://github.com/o/tap-code/actions/runs/1'},
            ],
          };
        }
        if (phase == 1 && calls < 4) {
          return {
            'available': true,
            'branch': 'main',
            'base': 'main',
            'commit': 'aaaa11110000',
            'commitSource': 'head',
            'upstream': 'origin/main',
            'ahead': 0,
            'behind': 0,
            'waitingForRuns': true,
            'checks': <Object>[],
          };
        }
        return {
          'available': true,
          'branch': 'main',
          'base': 'main',
          'commit': 'aaaa11110000',
          'commitSource': 'head',
          'upstream': 'origin/main',
          'ahead': 0,
          'behind': 0,
          'checks': [
            {
              'name': 'release-new',
              'state': 'pending',
              'queued': true,
              'url': 'https://github.com/o/tap-code/actions/runs/9',
            },
          ],
        };
      },
    });
    final space = PagesSpace(api);
    final runner = GitRunner(space, 's1', null);
    addTearDown(runner.dispose);
    const status = GitStatus(repo: true, branch: 'main', upstream: 'origin/main');
    VoidCallback? reload;

    await tester.pumpWidget(
      _wrap(
        PullLoader(
          space: space,
          session: 's1',
          git: null,
          builder: (_, info, onReload) {
            reload = onReload;
            return PullStrip(info: info, status: status, runner: runner, onReload: onReload, onLink: (_) {});
          },
        ),
        width: 360,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(calls, 1);
    expect(find.text('release'), findsOneWidget);

    // 推送後立即重讀：checks 為空但 waitingForRuns=true，畫面不消失，顯示等待並保留上一筆紀錄。
    phase = 1;
    reload!();
    await tester.pump();
    await tester.pump();
    expect(calls, 2);
    expect(find.text('GitHub Actions'), findsOneWidget);
    expect(find.text('等待开始'), findsOneWidget);
    expect(find.textContaining('当前提交 aaaa1111 · 等待 GitHub Actions 开始', findRichText: true), findsOneWidget);
    expect(find.textContaining('以下为上一提交 e6947c7e 的记录', findRichText: true), findsOneWidget);
    expect(find.text('release'), findsOneWidget);

    // 15 秒後重試一次（仍為空）。
    await tester.pump(const Duration(seconds: 15));
    await tester.pump();
    await tester.pump();
    expect(calls, 3);
    expect(find.text('等待开始'), findsOneWidget);

    // 再 15 秒後重試取得新 run：自動切到新提交的排隊項目。
    await tester.pump(const Duration(seconds: 15));
    await tester.pump();
    await tester.pump();
    expect(calls, 4);
    expect(find.text('release-new'), findsOneWidget);
    expect(find.text('排队'), findsOneWidget);
    expect(find.text('等待开始'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('waitingForRuns 連續重試逾 2 分鐘仍為空時停止輪詢，同提交 git 狀態再變不重新等待，新提交才重新等', (tester) async {
    var calls = 0;
    var commit = 'bbbb22220000';
    final api = PagesApi({
      'GET /sessions/s1/git': (_, _) => {'repo': true, 'branch': 'main'},
      'GET /sessions/s1/git/pr': (_, _) {
        calls++;
        return {
          'available': true,
          'branch': 'main',
          'base': 'main',
          'commit': commit,
          'commitSource': 'head',
          'upstream': 'origin/main',
          'ahead': 0,
          'behind': 0,
          'waitingForRuns': true,
          'checks': <Object>[],
        };
      },
    });
    final space = PagesSpace(api);
    final feed = GitFeed(space, 's1')..settle({'repo': true, 'branch': 'main'});
    final runner = GitRunner(space, 's1', feed);
    addTearDown(() {
      runner.dispose();
      feed.dispose();
    });
    const status = GitStatus(repo: true, branch: 'main', upstream: 'origin/main');

    await tester.pumpWidget(
      _wrap(
        PullLoader(
          space: space,
          session: 's1',
          git: feed,
          builder: (_, info, onReload) =>
              PullStrip(info: info, status: status, runner: runner, onReload: onReload, onLink: (_) {}),
        ),
        width: 360,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(calls, 1);
    expect(find.text('等待开始'), findsOneWidget);
    expect(find.text('正在等待 GitHub 建立工作流程，将自动刷新。'), findsOneWidget);

    // 總共重試 8 次（每 15 秒一次，共 2 分鐘），第 9 次拿到空結果後停止輪詢並收起。
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(seconds: 15));
      await tester.pump();
    }
    await tester.pump();
    expect(calls, 9);
    expect(find.text('等待开始'), findsNothing);

    await tester.pump(const Duration(seconds: 60));
    expect(calls, 9);

    // 同一提交在等滿 2 分鐘後，即使 CLI 改檔造成 git 狀態（revision）變動觸發重讀，也不應再重新開始等待或輪詢。
    feed.settle();
    await tester.pump();
    await tester.pump();
    expect(calls, 10);
    expect(find.text('等待开始'), findsNothing);
    await tester.pump(const Duration(seconds: 60));
    expect(calls, 10);

    // 換成新提交後才重新開始等待。
    commit = 'cccc33330000';
    feed.settle();
    await tester.pump();
    await tester.pump();
    expect(calls, 11);
    expect(find.text('等待开始'), findsOneWidget);
    expect(find.textContaining('当前提交 cccc3333 · 等待 GitHub Actions 开始', findRichText: true), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });
}
