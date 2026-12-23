// 搬自 web/src/turnResult.test.ts：同一批案例、同樣的預期值。vitest 的 toEqual 比 record（內容相同就相等），
// toMatchObject 逐欄比列出的欄位，網頁端的 undefined 是 null。
// 最後一組不在 turnResult.test.ts：isTestCommand 搬自 web/src/away.test.ts 的「認得常見的測試命令」；summaryPath 網頁端
// 沒有直接的測試，案例取自 web/src/files.test.ts 裡改名的那兩項（「舊 → 新」看新的那個）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/away.dart';
import 'package:tap_code/logic/files.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/turn_result.dart';

/// 網頁端測試的 `tool()`：結果的時刻預設是呼叫後 1 秒，`at` 有給時照給的。
Step tool(String key, String name, String summary, int at, [Result? result]) => ToolStep(
  key: key,
  id: key,
  name: name,
  summary: summary,
  at: at,
  result: result == null
      ? null
      : ResultEvent(
          uuid: 'r-$key',
          id: key,
          at: result.at ?? at + 1000,
          ok: result.ok,
          text: result.text,
          added: result.added,
          removed: result.removed,
        ),
);

typedef Result = ({bool ok, String? text, int? added, int? removed, int? at});

Result ok({String? text, int? added, int? removed, int? at}) =>
    (ok: true, text: text, added: added, removed: removed, at: at);

Result failed({String? text, int? at}) => (ok: false, text: text, added: null, removed: null, at: at);

final items = <Item>[
  UserItem(key: 'p1', at: 1, text: '修复移动端登录页'),
  StepsItem(
    key: 's1',
    steps: [
      tool('e1', 'Edit', 'src/login.tsx', 10, ok(added: 3, removed: 1)),
      tool(
        't1',
        'Bash',
        'npm test',
        20,
        failed(text: 'Exit code 1\n FAIL src/login.test.tsx\n Tests  1 failed | 11 passed (12)', at: 2400),
      ),
      tool('e2', 'Edit', 'src/login.tsx', 30, ok(added: 1, removed: 0)),
      tool('e3', 'Write', 'src/broken.ts', 31, failed(text: 'denied')),
      tool('t2', 'Bash', 'npm test', 40, ok(text: ' Test Files  3 passed (3)\n      Tests  12 passed (12)', at: 3040)),
      tool(
        'c1',
        'Bash',
        'git commit -m "修正登录页"',
        50,
        ok(text: '[main 1a2b3c4] 修正登录页\n 1 file changed, 4 insertions(+), 1 deletion(-)'),
      ),
    ],
  ),
  // 工作中插入的話：還是這一輪
  UserItem(key: 'ins', at: 60, text: '顺便看看安卓'),
  StepsItem(key: 's2', steps: [tool('e4', 'Edit', 'src/android.css', 70, ok(added: 2, removed: 2))]),
  AssistantItem(key: 'a1', at: 80, text: '改好了，测试全部通过。'),
  TurnItem(key: 'f1', at: 90, ms: 89000, cost: 0.42, prompt: 'p1'),
  UserItem(key: 'p2', at: 100, text: '再看看样式'),
  AssistantItem(key: 'a2', at: 110, text: '看过了。'),
  TurnItem(key: 'f2', at: 120, ms: 5000, prompt: 'p2'),
  UserItem(key: 'p3', at: 130, text: '跑一下测试'),
  StepsItem(key: 's3', steps: [tool('t3', 'Bash', 'cargo test', 140)]),
];

void main() {
  group('交付卡的證據', () {
    test('這一輪的改動、每次測試（退出碼、耗時、統計）、提交與收尾', () {
      final result = turnResult(items, 'p1')!;
      expect(result.finished, true);
      expect(result.ms, 89000);
      expect(result.reply, '改好了，测试全部通过。');
      expect(result.files, [
        (path: 'src/login.tsx', added: 4, removed: 1),
        (path: 'src/android.css', added: 2, removed: 2),
      ]);
      expect(
        [for (final run in result.tests) (ok: run.ok, code: run.code, ms: run.ms, counts: run.counts)],
        [
          (ok: false, code: 1, ms: 2380, counts: (passed: 11, failed: 1, total: 12)),
          (ok: true, code: 0, ms: 3000, counts: (passed: 12, failed: 0, total: 12)),
        ],
      );
      expect(testStatus(result.tests), TestStatus.pass);
      expect(result.commits, [(hash: '1a2b3c4', subject: '修正登录页', item: 's1')]);
    });

    test('沒跑過測試是未驗證；還在跑的是運行中', () {
      expect(testStatus(turnResult(items, 'p2')!.tests), TestStatus.none);
      final running = turnResult(items, 'p3')!;
      expect(running.finished, false);
      expect(testStatus(running.tests), TestStatus.running);
      expect(turnResult(items, 'missing'), isNull);
    });

    test('每一輪的結論、輪次與最後做完的一輪', () {
      // 收尾列：第一輪先失敗後通過（看最後一次），第二輪沒跑測試。
      expect(footerTestStatus(items, 5, 'p1'), TestStatus.pass);
      expect(footerTestStatus(items, 8, 'p2'), TestStatus.none);
      expect(roundPrompts(items), ['p1', 'p2', 'p3']);
      expect(latestFinished(items), 'p2');
    });

    test('带上失败的测试继续：帶上沒通過的測試（命令、退出碼、失敗的那幾行）與還沒確認的條件', () {
      final failedRound = turnResult([
        UserItem(key: 'q', at: 1, text: '修一下'),
        StepsItem(
          key: 's',
          steps: [
            tool(
              't',
              'Bash',
              'npm test',
              2,
              failed(
                text: 'Exit code 1\n FAIL src/login.test.tsx > 跳转\n  ✕ redirects after login (12 ms)\nTests  1 failed | 11 passed (12)',
              ),
            ),
          ],
        ),
      ], 'q')!;
      expect(failedRound.tests[0].failures, [
        'FAIL src/login.test.tsx > 跳转',
        '✕ redirects after login (12 ms)',
        'Tests  1 failed | 11 passed (12)',
      ]);
      expect(
        reviseDraft(failedRound, ['错误提示清楚']),
        [
          '这一轮最后一次测试没有通过：npm test（退出码 1）',
          '  FAIL src/login.test.tsx > 跳转',
          '  ✕ redirects after login (12 ms)',
          '  Tests  1 failed | 11 passed (12)',
          '还没确认的完成条件：错误提示清楚',
          '请接着修复：',
        ].join('\n'),
      );
      expect(reviseDraft(turnResult(items, 'p2')!, []), '请接着修复：');
    });

    test('認得常見測試工具的統計與 git commit 的輸出', () {
      expect(
        testCounts(
          'test result: ok. 248 passed; 0 failed; 2 ignored\ntest result: FAILED. 3 passed; 1 failed; 0 ignored',
        ),
        (passed: 251, failed: 1, total: 252),
      );
      expect(testCounts('Tests:       1 failed, 11 passed, 12 total'), (passed: 11, failed: 1, total: 12));
      expect(testCounts('======= 2 failed, 10 passed in 0.12s ======='), (passed: 10, failed: 2, total: 12));
      expect(testCounts('  12 passed (3.2s)'), (passed: 12, failed: 0, total: 12));
      expect(testCounts('ok  \tgithub.com/x/y\t0.1s'), isNull);
      expect(commitOf('[feature/login (root-commit) 9f8e7d6] 初始化'), (hash: '9f8e7d6', subject: '初始化'));
      expect(commitOf('nothing to commit, working tree clean'), isNull);
    });
  });

  group('測試照命令分套', () {
    List<Item> round(List<Step> steps) => [
      UserItem(key: 'p', at: 1, text: '修好登录'),
      StepsItem(key: 's', steps: steps),
      TurnItem(key: 'd', at: 900, ms: 800, prompt: 'p'),
    ];

    test('同一套測試的識別不管 cd、環境變數、管線與重導向', () {
      expect(suiteOf('cd /work/web && CI=1 npx vitest run 2>&1 | tail -20'), 'npx vitest run');
      expect(suiteOf('npx vitest run'), 'npx vitest run');
      expect(suiteOf('timeout 300 cargo test -q || true'), 'cargo test');
      expect(suiteOf('npx vitest run src/login.test.ts'), isNot(suiteOf('npx vitest run')));
    });

    test('不同套：還有一套失敗就不是通過（pytest 2 失敗、npm test 12 通過）', () {
      final items = round([
        tool('a', 'Bash', 'pytest', 10, failed(text: 'Exit code 1\n==== 2 failed, 30 passed in 3.1s ====')),
        tool('b', 'Bash', 'npm test', 20, ok(text: 'Tests  12 passed (12)')),
      ]);
      final result = turnResult(items, 'p')!;
      expect(testStatus(result.tests), TestStatus.fail);
      expect(footerTestStatus(items, 2, 'p'), TestStatus.fail);
      expect(
        [for (final suite in testSuites(result.tests)) '${suite.key}:${suite.status.name}'],
        ['pytest:fail', 'npm test:pass'],
      );
      expect(reviseDraft(result, []), contains('这一轮最后一次测试没有通过：pytest（退出码 1）'));
    });

    test('同一套先失敗、重跑通過：算修好了', () {
      final items = round([
        tool('a', 'Bash', 'cd web && npm test 2>&1 | tail -5', 10, failed(text: 'Exit code 1')),
        tool('b', 'Bash', 'npm test', 20, ok()),
      ]);
      expect(testStatus(turnResult(items, 'p')!.tests), TestStatus.pass);
      expect(footerTestStatus(items, 2, 'p'), TestStatus.pass);
    });

    test('先只跑一部分失敗、後來整套通過：整套蓋過那一部分', () {
      final items = round([
        tool('a', 'Bash', 'npm test -- date', 10, failed(text: 'Exit code 1')),
        tool('b', 'Bash', 'npm test', 20, ok()),
      ]);
      final result = turnResult(items, 'p')!;
      expect(testStatus(result.tests), TestStatus.pass);
      expect(testSuites(result.tests)[0].covered, 'npm test');
      expect(reviseDraft(result, []), '请接着修复：');
      // 只影響輸出的參數算同一套
      expect(suiteOf('cargo test -q --color=always'), suiteOf('cargo test'));
    });

    test('整套失敗後只重跑一部分通過：整套還是算失敗', () {
      final items = round([
        tool('a', 'Bash', 'npx vitest run', 10, failed(text: 'Exit code 1')),
        tool('b', 'Bash', 'npx vitest run src/login.test.ts', 20, ok()),
      ]);
      expect(testStatus(turnResult(items, 'p')!.tests), TestStatus.fail);
    });

    test('一套失敗、另一套還在跑：未通過；只有在跑的：運行中', () {
      final failing = round([tool('a', 'Bash', 'pytest', 10, failed()), tool('b', 'Bash', 'npm test', 20)]);
      expect(testStatus(turnResult(failing, 'p')!.tests), TestStatus.fail);
      final rerun = round([tool('a', 'Bash', 'pytest', 10, failed()), tool('b', 'Bash', 'pytest', 20)]);
      expect(testStatus(turnResult(rerun, 'p')!.tests), TestStatus.running);
    });
  });

  group('收尾列上方的成果摘要', () {
    test('改了幾個檔案（+行 −行）、測試照套算、只有一套時帶統計', () {
      final outcome = roundOutcome(items, 5, 'p1');
      expect(outcome.files, 2);
      expect(outcome.added, 6);
      expect(outcome.removed, 3);
      expect(outcome.tests, TestStatus.pass);
      expect(outcome.suites, 1);
      expect(outcome.failing, 0);
      expect(outcome.counts?.passed, 12);
      expect(outcome.counts?.total, 12);
    });

    test('兩套一套失敗：未通過、1/2 套，不帶統計；沒改檔案也沒跑測試的一輪什麼都沒有', () {
      final round = <Item>[
        UserItem(key: 'p', at: 1, text: '修好登录'),
        StepsItem(
          key: 's',
          steps: [
            tool('a', 'Bash', 'pytest', 10, failed(text: '==== 2 failed, 30 passed in 3.1s ====')),
            tool('b', 'Bash', 'npm test', 20, ok(text: 'Tests  12 passed (12)')),
          ],
        ),
        TurnItem(key: 'd', at: 900, ms: 800, prompt: 'p'),
      ];
      final outcome = roundOutcome(round, 2, 'p');
      expect(outcome.files, 0);
      expect(outcome.tests, TestStatus.fail);
      expect(outcome.suites, 2);
      expect(outcome.failing, 1);
      expect(outcome.counts, isNull);
      final chat = <Item>[UserItem(key: 'q', at: 1, text: '解释一下'), TurnItem(key: 'e', at: 9, ms: 8, prompt: 'q')];
      final plain = roundOutcome(chat, 1, 'q');
      expect(plain.files, 0);
      expect(plain.tests, TestStatus.none);
      expect(plain.suites, 0);
    });

    test('放到后台跑的测试还没有结果：写没有跑完，不算通过', () {
      final round = <Item>[
        UserItem(key: 'p', at: 1, text: '跑一下测试'),
        StepsItem(
          key: 's',
          steps: [
            tool(
              'a',
              'Bash',
              'npm test -- --watch',
              10,
              ok(text: 'Command running in background with ID: b2. Output is being written to: /tmp/x/b2.output'),
            ),
          ],
        ),
        TurnItem(key: 'd', at: 900, ms: 800, prompt: 'p'),
      ];
      final outcome = roundOutcome(round, 2, 'p');
      expect(outcome.tests, TestStatus.running);
      expect(outcome.suites, 1);
      expect(turnResult(round, 'p')?.tests[0].ok, isNull);
    });

    test('后台跑的测试：结束通知补上结果，隔了别的提问才到的也算', () {
      List<Item> round(List<Item> after) => [
        UserItem(key: 'p', at: 1, text: '跑一下测试'),
        StepsItem(key: 's', steps: [_background('a', '在背景运行测试')]),
        TurnItem(key: 'd', at: 900, ms: 800, prompt: 'p'),
        ...after,
      ];
      final passed = round([_notice('Background command "在背景运行测试" completed (exit code 0)')]);
      expect(roundOutcome(passed, 2, 'p').tests, TestStatus.pass);
      expect(turnResult(passed, 'p')?.tests[0].ok, isTrue);
      final failedRun = round([_notice('Background command "在背景运行测试" failed with exit code 1')]);
      expect(roundOutcome(failedRun, 2, 'p').tests, TestStatus.fail);
      expect(turnResult(failedRun, 'p')?.tests[0].ok, isFalse);
      // 別的背景命令的通知：仍是沒有跑完。
      final other = round([_notice('Background command "启动开发服务器" completed (exit code 0)')]);
      expect(roundOutcome(other, 2, 'p').tests, TestStatus.running);
      // 隔了別的提問、那一輪也做完了才到：第一輪照樣補上。
      final later = round([
        UserItem(key: 'q', at: 1000, text: '再看看'),
        AssistantItem(key: 'r', at: 1100, text: '在看'),
        TurnItem(key: 'd2', at: 1200, ms: 100, prompt: 'q'),
        _notice('Background command "在背景运行测试" completed (exit code 1: No matches found)'),
      ]);
      expect(roundOutcome(later, 2, 'p').tests, TestStatus.fail);
      expect(turnResult(later, 'p')?.tests[0].ok, isFalse);
      // 這一輪還沒做完時就到的通知也算。
      final early = <Item>[
        UserItem(key: 'p', at: 1, text: '跑一下测试'),
        StepsItem(key: 's', steps: [_background('a', '在背景运行测试')]),
        _notice('Background command "在背景运行测试" completed (exit code 0)'),
        TurnItem(key: 'd', at: 900, ms: 800, prompt: 'p'),
      ];
      expect(roundOutcome(early, 3, 'p').tests, TestStatus.pass);
      expect(turnResult(early, 'p')?.tests[0].ok, isTrue);
    });

    test('同一个说明跑过几次：有工具调用 ID 时照 ID 对，没有时对最早一次还没结束的', () {
      List<Item> rounds(List<Item> after) => [
        UserItem(key: 'p', at: 1, text: '跑测试'),
        StepsItem(key: 's1', steps: [_background('a', '跑测试')]),
        TurnItem(key: 'd1', at: 100, ms: 90, prompt: 'p'),
        UserItem(key: 'q', at: 200, text: '停掉重跑'),
        StepsItem(key: 's2', steps: [_background('b', '跑测试')]),
        TurnItem(key: 'd2', at: 300, ms: 90, prompt: 'q'),
        ...after,
      ];
      // 第一次被停掉、沒有通知；第二次的通知帶 ID：結果給第二次。
      final byId = rounds([_notice('Background command "跑测试" completed (exit code 0)', tool: 'b')]);
      expect(backgroundEnds(byId), {'b': true});
      expect(roundOutcome(byId, 2, 'p').tests, TestStatus.running);
      expect(roundOutcome(byId, 5, 'q').tests, TestStatus.pass);
      // 帶的 ID 不在清單裡（開它的那一步還沒讀進來）：不照說明猜。
      expect(backgroundEnds(rounds([_notice('Background command "跑测试" completed (exit code 0)', tool: 'x')])), isEmpty);
      // 舊版後端沒有 ID：照順序對，第一則給第一次、第二則給第二次。
      final byName = rounds([
        _notice('Background command "跑测试" failed with exit code 2'),
        _notice('Background command "跑测试" completed (exit code 0)'),
      ]);
      expect(backgroundEnds(byName), {'a': false, 'b': true});
      expect(turnResult(byName, 'p')?.tests[0].ok, isFalse);
      expect(turnResult(byName, 'q')?.tests[0].ok, isTrue);
    });

    test('说明被截断过（结尾「…」）：照开头对', () {
      final long = '在背景运行全部测试' * 12;
      final items = <Item>[
        UserItem(key: 'p', at: 1, text: '跑测试'),
        StepsItem(key: 's', steps: [_background('a', '${long.substring(0, 80)}…')]),
        TurnItem(key: 'd', at: 100, ms: 90, prompt: 'p'),
        _notice('Background command "$long" completed (exit code 0)'),
      ];
      expect(backgroundEnds(items), {'a': true});
    });
  });

  group('用到的 away.ts、files.ts', () {
    test('認得常見的測試命令', () {
      for (final command in [
        'npm test',
        'pnpm run test -- x',
        'npx vitest run',
        'cargo test -p a',
        'go test ./...',
        'python -m pytest',
        'cd web && npm test',
        './gradlew :app:test',
        'make check',
        'node --test',
      ]) {
        expect(isTestCommand(command), true, reason: command);
      }
      for (final command in ['npm run build', 'cat test.txt', 'git status', 'ls tests/']) {
        expect(isTestCommand(command), false, reason: command);
      }
    });

    test('工具摘要裡的路徑：改名寫成「舊 → 新」，取新的那個', () {
      expect(summaryPath('old.md → notes/new.md'), 'notes/new.md');
      expect(summaryPath('old.svg → icons/new.svg'), 'icons/new.svg');
      expect(summaryPath('  src/login.tsx '), 'src/login.tsx');
    });
  });
}

/// 放到背景跑的測試：結果只有「已在背景執行」，照說明或工具呼叫 ID 等結束通知。
ToolStep _background(String id, String description) => ToolStep(
  key: id,
  id: id,
  name: 'Bash',
  summary: 'npm test',
  description: description,
  at: 10,
  result: ResultEvent(
    uuid: 'r-$id',
    id: id,
    at: 20,
    ok: true,
    text: 'Command running in background with ID: b-$id. Output is being written to: /tmp/b-$id.output',
  ),
);

NoticeItem _notice(String text, {String? tool}) => NoticeItem(key: 'n-$text-$tool', text: text, tool: tool);
