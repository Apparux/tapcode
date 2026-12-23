// GitFeed 讀取失敗的路徑：後端只在確定不是倉庫時回 repo:false，逾時、倉庫損壞等其他失敗回錯誤。
// 沒有上一次的時，known 當成不是倉庫（狀態列畫資料夾），remembered 是 null、error 寫原因（右側欄「改动」顯示錯誤與重試）；
// 有上一次的就沿用；之後讀成功就清掉失敗。寫入成功但沒帶狀態時 GitRunner 另外重讀一次。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/state/git_feed.dart';
import 'package:tap_code/state/git_runner.dart';

import 'pages_fakes.dart' show PagesApi, PagesSpace;

void main() {
  test('讀取失敗、沒有上一次的：當成不是倉庫，寫出原因；之後讀成功就清掉', () async {
    var fail = true;
    final api = PagesApi({
      'GET /projects/p1/git': (_, _) =>
          fail ? ApiError('git 太久没有回应', 400) : {'repo': true, 'branch': 'main', 'files': <Object>[]},
    });
    final feed = GitFeed.project(PagesSpace(api), 'p1');
    addTearDown(feed.dispose);
    await pumpEventQueue();
    expect(feed.status, isNull);
    expect(feed.failed, isTrue);
    expect(feed.error, contains('git 太久没有回应'));
    expect(feed.remembered, isNull);
    expect(feed.known?['repo'], isFalse);

    fail = false;
    await feed.refresh();
    expect(feed.failed, isFalse);
    expect(feed.error, isNull);
    expect(feed.known?['branch'], 'main');
    expect(feed.remembered?['branch'], 'main');
  });

  test('讀取失敗、有上一次的：沿用上一次的分支，不當成資料夾，另外寫出原因', () async {
    final space = PagesSpace(PagesApi({'GET /projects/p2/git': (_, _) => ApiError('git 太久没有回应', 400)}));
    final first = GitFeed.project(space, 'p2')..settle({'repo': true, 'branch': 'dev', 'files': <Object>[]});
    first.dispose();
    final again = GitFeed.project(space, 'p2');
    addTearDown(again.dispose);
    await pumpEventQueue();
    expect(again.failed, isTrue);
    expect(again.error, isNotNull);
    expect(again.known?['branch'], 'dev');
    expect(again.remembered?['branch'], 'dev');
  });

  test('寫入成功但沒帶狀態（後端讀狀態逾時）：GitRunner 另外重讀一次', () async {
    final api = PagesApi({
      'POST /sessions/s1/git/commit': (_, _) => {'message': '已提交'},
      'GET /sessions/s1/git': (_, _) => {'repo': true, 'branch': 'main', 'files': <Object>[]},
    });
    final space = PagesSpace(api);
    final feed = GitFeed(space, 's1')..settle({'repo': true, 'branch': 'main', 'files': <Object>[]});
    final runner = GitRunner(space, 's1', feed);
    addTearDown(() {
      runner.dispose();
      feed.dispose();
    });
    final done = await runner.run('commit', {'message': 'x'});
    expect(done.message, '已提交');
    expect(done.status, isNull);
    await pumpEventQueue();
    expect(api.sent('GET', '/sessions/s1/git'), hasLength(1));
  });
}
