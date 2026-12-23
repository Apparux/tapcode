// 搬自 web/src/sessionOrder.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/session_order.dart';
import 'package:tap_code/state/prefs.dart';

const hour = 3600_000;
const now = 100 * hour;

Session make(String id, [Json patch = const {}]) => Session.fromJson({
  'id': id,
  'projectId': 'a',
  'title': id,
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': now - hour,
  'status': 'running',
  'exitCode': null,
  ...patch,
});

const localProjects = [Project(id: 'a', name: 'alpha', path: '/a'), Project(id: 'b', name: 'beta', path: '/b')];

NavState state(
  List<Session> sessions, {
  List<Project> projects = localProjects,
  String? activeId,
  List<String> collapsed = const [],
  List<String> endedOpen = const [],
  List<String> servers = const [],
}) => NavState(
  sessions: sessions,
  projects: projects,
  activeId: activeId,
  collapsed: collapsed,
  endedOpen: endedOpen,
  servers: servers,
);

List<String> shown(NavState value) {
  final order = navOrder(value);
  return [
    for (final session in order.all)
      if (order.visible.contains(session.id)) session.id,
  ];
}

List<String> ids(List<Session> list) => [for (final session in list) session.id];

// 資料夾 alpha：a1（新）、a2；資料夾 beta（較早建立）：b1；置頂：p。
final a1 = make('a1', {'createdAt': now - hour});
final a2 = make('a2', {'createdAt': now - 2 * hour});
final b1 = make('b1', {'projectId': 'b', 'createdAt': now - 3 * hour});
final pinned = make('p', {'projectId': 'b', 'createdAt': now - 4 * hour, 'pinnedAt': now});
final old = make('old', {
  'status': 'exited',
  'createdAt': now - 50 * hour,
  'activity': {'lastOutputAt': now - 40 * hour},
});
final all = [a1, a2, b1, pinned, old];

void main() {
  group('sidebar order', () {
    test('lists pinned sessions first, then each folder; ended ones only when their fold is open', () {
      expect(shown(state(all)), ['p', 'a2', 'a1', 'b1']);
      expect(shown(state(all, endedOpen: ['a'])), ['p', 'a2', 'a1', 'old', 'b1']);
    });

    test('skips collapsed folders', () {
      expect(shown(state(all, collapsed: ['a'])), ['p', 'b1']);
      expect(shown(state(all, collapsed: ['a'], endedOpen: ['a'])), ['p', 'b1']);
    });

    test('keeps the ended session you are looking at in view', () {
      // 收著時正在看的已結束會話留在原資料夾可見列（按建立時間排在較晚建立的會話前）；展開時在「已结束」裡原本的位置。
      expect(shown(state(all, activeId: 'old')), ['p', 'old', 'a2', 'a1', 'b1']);
    });
  });

  group('项目分组排序与项目内稳定排序', () {
    test('项目分组按最近一段工作的起点降序排列，项目内会话固定按会话名+agent+创建时间排序', () {
      final alphaHot = make('a-hot', {
        'projectId': 'a',
        'createdAt': now - 10 * hour,
        'cli': {'state': 'busy', 'since': now - 10, 'workingSince': now - 2 * hour},
      });
      final alphaCold = make('a-cold', {'projectId': 'a', 'createdAt': now - 3 * hour});
      Session beta(int start) => make('b-hot', {
        'projectId': 'b',
        'createdAt': now - 20 * hour,
        'cli': {'state': 'busy', 'since': start, 'workingSince': start},
      });
      final layout = navLayout([alphaCold, alphaHot, beta(now - hour)], localProjects);
      expect([for (final g in layout.groups) g.key], ['b', 'a']);
      expect(ids(layout.groups[1].sessions), ['a-hot', 'a-cold']);

      // beta 的這段工作開始得比較早時 alpha 在前；alpha 內兩列的次序不受影響。
      final flipped = navLayout([alphaCold, alphaHot, beta(now - 5 * hour)], localProjects);
      expect([for (final g in flipped.groups) g.key], ['a', 'b']);
      expect(ids(flipped.groups[0].sessions), ['a-hot', 'a-cold']);
    });

    test('多个项目同时工作：输出时间轮流超前、等你确认、做完都不改变项目次序，再交给它新的一段才排到前面', () {
      Session run(String project, Json cli, int lastOutputAt) => make('$project-run', {
        'projectId': project,
        'createdAt': now - 9 * hour,
        'cli': cli,
        'activity': {'lastOutputAt': lastOutputAt},
      });
      Json busy(int start) => {'state': 'busy', 'since': start, 'workingSince': start};
      List<String> groups(Session a, Session b) => [
        for (final g in navLayout([a, b], localProjects).groups) g.key,
      ];
      const alphaStart = now - 2 * hour;
      const betaStart = now - hour;

      // 兩個項目輪流輸出。
      for (var at = 0; at < 6; at++) {
        final a = run('a', busy(alphaStart), now + at * 1000 + (at.isEven ? 500 : 0));
        final b = run('b', busy(betaStart), now + at * 1000 + (at.isEven ? 0 : 500));
        expect(groups(a, b), ['b', 'a'], reason: '第 $at 次輸出');
      }

      // alpha 停下來等你確認、接著做完（空閒時只有 workedMs），最後輸出都比 beta 晚。
      final beta = run('b', busy(betaStart), now + 6000);
      final waiting = {'state': 'waiting', 'since': now + 7000, 'workingSince': alphaStart};
      expect(groups(run('a', waiting, now + 7000), beta), ['b', 'a']);
      final done = {'state': 'idle', 'since': now + 8000, 'workedMs': now + 8000 - alphaStart};
      expect(groups(run('a', done, now + 8000), beta), ['b', 'a']);

      // 你再送新的話給 alpha：新的一段，排到前面。
      expect(groups(run('a', busy(now + 9000), now + 9000), beta), ['a', 'b']);
    });

    test('workStartedAt：没有工作状态或还没做过事的取创建时间，已结束的取最后输出时间', () {
      const created = now - 4 * hour;
      const output = {'lastOutputAt': now};
      int at(Json patch) => workStartedAt(make('s', {'createdAt': created, 'activity': output, ...patch}));
      expect(at({'agent': 'shell'}), created);
      expect(
        at({
          'cli': {'state': 'idle', 'since': now - hour},
        }),
        created,
      );
      expect(
        at({
          'cli': {'state': 'waiting', 'since': now - hour, 'prompt': 'trust'},
        }),
        created,
      );
      expect(at({'status': 'exited'}), now);
    });

    test('同一项目内多会话按 会话名（自然序）→ agent → 创建时间 排序，且运行中输出与 terminalTitle 变动不改变顺序', () {
      final sTask10 = make('s-task10', {
        'name': '任务 10',
        'agent': 'claude',
        'createdAt': now - 10 * hour,
        'activity': {'lastOutputAt': now},
      });
      final sTask2Codex = make('s-task2-codex', {
        'name': '任务 2',
        'agent': 'codex',
        'createdAt': now - 9 * hour,
        'activity': {'lastOutputAt': now - 5 * hour},
      });
      final sTask2ClaudeNew = make('s-task2-claude-new', {
        'name': '任务 2',
        'agent': 'claude',
        'createdAt': now - 2 * hour,
        'activity': {'lastOutputAt': now - 10},
      });
      final sTask2ClaudeOld = make('s-task2-claude-old', {
        'name': '任务 2',
        'agent': 'claude',
        'createdAt': now - 8 * hour,
        'activity': {'lastOutputAt': now - 8 * hour},
      });
      final sTask2Agy = make('s-task2-agy', {
        'topic': '任务 2',
        'agent': 'agy',
        'createdAt': now - hour,
        'activity': {'lastOutputAt': now - hour},
      });
      final sShell = make('s-shell', {
        'title': 'alpha · 终端',
        'agent': 'shell',
        'executable': 'bash',
        'createdAt': now - 12 * hour,
        'terminalTitle': 'npm run dev',
      });

      final initial = [sTask10, sTask2Codex, sTask2ClaudeNew, sTask2ClaudeOld, sTask2Agy, sShell];
      final expectedOrder = [
        's-shell', // alpha · 终端
        's-task2-agy', // 任务 2 · Antigravity
        's-task2-claude-old', // 任务 2 · Claude Code（较早创建）
        's-task2-claude-new', // 任务 2 · Claude Code（较晚创建）
        's-task2-codex', // 任务 2 · Codex
        's-task10', // 任务 10（自然序排在 任务 2 之后）
      ];

      final before = navLayout(initial, localProjects, const [], false);
      expect(ids(before.groups.single.sessions), expectedOrder);

      // 模擬多個會話同時持續輸出、CLI 狀態切換、終端 OSC 標題高頻跳動。
      final mutated = [
        make('s-task10', {
          'name': '任务 10',
          'agent': 'claude',
          'createdAt': now - 10 * hour,
          'terminalTitle': '✳ Running tests...',
          'cli': {'state': 'working', 'since': now + 9000},
          'activity': {'lastOutputAt': now + 9999},
        }),
        make('s-task2-codex', {
          'name': '任务 2',
          'agent': 'codex',
          'createdAt': now - 9 * hour,
          'terminalTitle': 'zzz-last | /a',
          'activity': {'lastOutputAt': now + 100},
        }),
        make('s-task2-claude-new', {
          'name': '任务 2',
          'agent': 'claude',
          'createdAt': now - 2 * hour,
          'activity': {'lastOutputAt': now + 8888},
        }),
        make('s-task2-claude-old', {
          'name': '任务 2',
          'agent': 'claude',
          'createdAt': now - 8 * hour,
          'activity': {'lastOutputAt': now - 8 * hour},
        }),
        make('s-task2-agy', {
          'topic': '任务 2',
          'agent': 'agy',
          'createdAt': now - hour,
          'terminalTitle': '⠋ Thinking',
          'activity': {'lastOutputAt': now + 5000},
        }),
        make('s-shell', {
          'title': 'alpha · 终端',
          'agent': 'shell',
          'executable': 'bash',
          'createdAt': now - 12 * hour,
          'terminalTitle': '~~~zsh: cargo test~~~',
          'activity': {'lastOutputAt': now + 7777},
        }),
      ];
      final after = navLayout(mutated, localProjects, const [], false);
      expect(ids(after.groups.single.sessions), expectedOrder);
    });

    test('重连或切换模型接替（replaces）后沿用最初创建时间，不跳到末尾', () {
      final firstOld = make('s1-old', {
        'topic': '修复构建',
        'agent': 'agy',
        'createdAt': now - 5 * hour,
        'status': 'exited',
      });
      final second = make('s2', {'topic': '修复构建', 'agent': 'agy', 'createdAt': now - 3 * hour});
      final firstReconnected = make('s1-new', {
        'topic': '修复构建',
        'agent': 'agy',
        'createdAt': now - 10,
        'replaces': 's1-old',
      });
      final allWithHistory = [firstOld, second, firstReconnected];
      expect(shown(state(allWithHistory)), ['s1-new', 's2']);
    });

    test('多方案（compare）整组聚拢并以方案组标题参与项目内排序', () {
      final soloBefore = make('solo-a', {'name': 'A 巡检', 'createdAt': now - hour});
      final soloAfter = make('solo-z', {'name': 'Z 验收', 'createdAt': now - 10 * hour});
      final planB = make('plan-b', {
        'topic': 'M 改造方案',
        'createdAt': now - 4 * hour,
        'compare': {'id': 'cmp-1', 'plan': 'B'},
      });
      final planLead = make('plan-lead', {
        'name': '统筹：M 改造方案',
        'createdAt': now - 5 * hour,
        'compare': {'id': 'cmp-1', 'lead': true},
      });
      final planA = make('plan-a', {
        'topic': 'M 改造方案',
        'createdAt': now - 3 * hour,
        'compare': {'id': 'cmp-1', 'plan': 'A'},
      });
      final layout = navLayout([soloAfter, planB, soloBefore, planA, planLead], localProjects, const [], false);
      expect(ids(layout.groups.single.sessions), ['solo-a', 'plan-lead', 'plan-a', 'plan-b', 'solo-z']);
    });

    test('Prefs.sidebarSort 按直连工作区持久化且同步作用于 navOrder', () {
      final prefs = Prefs.memory();
      prefs.useWorkspace('srv-1');
      expect(prefs.sidebarSort, NavSort.active);
      prefs.sidebarSort = NavSort.project;
      expect(prefs.sidebarSort, NavSort.project);

      prefs.useWorkspace('srv-2');
      expect(prefs.sidebarSort, NavSort.active);
      prefs.useWorkspace('srv-1');
      expect(prefs.sidebarSort, NavSort.project);

      // beta 活跃度更高，但固定项目顺序（NavSort.project）下 alpha 仍排在 beta 之前。
      final betaNewer = make('b-new', {
        'projectId': 'b',
        'name': 'B 任务',
        'createdAt': now - hour,
        'activity': {'lastOutputAt': now + 100},
      });
      final alphaOlder = make('a-old', {'projectId': 'a', 'name': 'A 任务', 'createdAt': now - 5 * hour});
      final byActive = navOrder(
        NavState(sessions: [betaNewer, alphaOlder], projects: localProjects, activeId: null, collapsed: const []),
      );
      expect(ids(byActive.all), ['b-new', 'a-old']);
      final byProject = navOrder(
        NavState(
          sessions: [betaNewer, alphaOlder],
          projects: localProjects,
          activeId: null,
          collapsed: const [],
          sort: prefs.sidebarSort,
        ),
      );
      expect(ids(byProject.all), ['a-old', 'b-new']);
    });

    test('includeEmpty 为 true 时保留空项目分组，排在有会话的项目后面；false 时过滤空项目', () {
      const withEmpty = [...localProjects, Project(id: 'c', name: 'empty-proj', path: '/c')];
      final full = navLayout([a1], withEmpty);
      expect([for (final g in full.groups) g.key], ['a', 'b', 'c']);
      expect(full.groups[1].sessions, isEmpty);
      expect(full.groups[2].sessions, isEmpty);
      final compact = navLayout([a1], withEmpty, const [], false);
      expect([for (final g in compact.groups) g.key], ['a']);
    });
  });

  group('其他服务器的分组', () {
    // mac 的項目 m（會話 m1 比本機的都新）、linux 的項目 l；兩台各有一個找不到項目的會話。
    const remoteProjects = [
      ...localProjects,
      Project(id: 'm', name: 'mac-app', path: '/m', server: 'mac'),
      Project(id: 'l', name: 'linux-app', path: '/l', server: 'linux'),
    ];
    final m1 = make('m1', {'projectId': 'm', 'server': 'mac', 'createdAt': now});
    final mx = make('mx', {'projectId': 'gone', 'server': 'mac', 'createdAt': now - 5 * hour});
    final l1 = make('l1', {'projectId': 'l', 'server': 'linux', 'createdAt': now - 6 * hour});
    final lx = make('lx', {'projectId': 'gone', 'server': 'linux', 'createdAt': now - 7 * hour});
    final everyone = [...all, m1, mx, l1, lx];
    const servers = ['linux', 'mac'];

    test('本机的在前，其他服务器照设置里的顺序接在后面；找不到项目的各台各一组', () {
      expect(shown(state(everyone, projects: remoteProjects, servers: servers)), [
        'p',
        'a2',
        'a1',
        'b1',
        'l1',
        'lx',
        'm1',
        'mx',
      ]);
    });

    test('收起整台时跳过那台的全部', () {
      expect(shown(state(everyone, projects: remoteProjects, servers: servers, collapsed: ['server:linux'])), [
        'p',
        'a2',
        'a1',
        'b1',
        'm1',
        'mx',
      ]);
    });
  });

  group('ended sessions fold away', () {
    Session ended(String id, [Json patch = const {}]) => make(id, {'status': 'exited', ...patch});

    test('keeps running sessions on top and folds the ended ones, each in their own order', () {
      final list = [
        make('r1'),
        ended('e1'),
        make('r2'),
        ended('e2', {'status': 'interrupted'}),
      ];
      final (:live, ended: folded) = splitEnded(list, null, false);
      expect(ids(live), ['r1', 'r2']);
      expect(ids(folded), ['e1', 'e2']);
    });

    test('keeps a set of plans together until every plan has ended', () {
      Json compare(String plan) => {
        'compare': {'id': 'c1', 'plan': plan},
      };
      final mixed = [make('pa', compare('A')), ended('pb', compare('B'))];
      expect(ids(splitEnded(mixed, null, false).live), ['pa', 'pb']);
      final over = [ended('pa', compare('A')), ended('pb', compare('B'))];
      expect(ids(splitEnded(over, null, false).ended), ['pa', 'pb']);
    });

    test('shows the ended session you are on while folded, and leaves it in place when open', () {
      final list = [make('r1'), ended('e1'), ended('e2')];
      expect(ids(splitEnded(list, 'e2', false).live), ['r1', 'e2']);
      expect(ids(splitEnded(list, 'e2', true).ended), ['e1', 'e2']);
    });

    test('主動休眠（hibernated）的會話視為 live 保留在原專案與方案組中，不掃入已結束', () {
      final hibernated = ended('h1', {'hibernated': true});
      final normalEnded = ended('e1');
      final running = make('r1');
      expect(isLiveSession(running), isTrue);
      expect(isLiveSession(hibernated), isTrue);
      expect(isLiveSession(normalEnded), isFalse);

      final (:live, ended: folded) = splitEnded([running, hibernated, normalEnded], null, false);
      expect(ids(live), ['r1', 'h1']);
      expect(ids(folded), ['e1']);

      // 即使未展開 endedOpen，navOrder 亦在原專案位置直接呈現休眠會話（同名稱、同 CLI、同建立時間時按 ID 決勝）。
      expect(shown(state([running, hibernated, normalEnded])), ['h1', 'r1']);

      // 方案組中只要仍有休眠中的方案，整組方案亦保留於 live。
      Json compare(String plan) => {
        'compare': {'id': 'c-hib', 'plan': plan},
      };
      final plans = [
        ended('pa', {...compare('A'), 'hibernated': true}),
        ended('pb', compare('B')),
      ];
      expect(ids(splitEnded(plans, null, false).live), ['pa', 'pb']);
      expect(splitEnded(plans, null, false).ended, isEmpty);
    });
  });

  group('step through sessions', () {
    final order = navOrder(state(all));
    final rows = order.all;
    final visible = order.visible;

    test('moves one row up or down and stops at the ends', () {
      expect(stepSession(rows, visible, 'a2', 1), 'a1');
      expect(stepSession(rows, visible, 'a2', -1), 'p');
      expect(stepSession(rows, visible, 'p', -1), isNull);
      expect(stepSession(rows, visible, 'b1', 1), isNull);
    });

    test('starts from the top or the bottom without a current session', () {
      expect(stepSession(rows, visible, null, 1), 'p');
      expect(stepSession(rows, visible, null, -1), 'b1');
    });

    test('goes back to where it came from', () {
      // 從最舊的會話往下走，往回走一步就回到它（「已结束」展開著）。
      final before = navOrder(state(all, activeId: 'old', endedOpen: ['a']));
      final next = stepSession(before.all, before.visible, 'old', 1)!;
      expect(next, 'b1');
      final after = navOrder(state(all, activeId: next, endedOpen: ['a']));
      expect(stepSession(after.all, after.visible, next, -1), 'old');
    });

    test('steps over the ended sessions folded away', () {
      final order = navOrder(state(all, activeId: 'a1'));
      expect(stepSession(order.all, order.visible, 'a1', 1), 'b1');
    });

    test('finds the neighbours of a session inside a collapsed folder', () {
      final folded = navOrder(state(all, collapsed: ['a'], activeId: 'a2'));
      expect(stepSession(folded.all, folded.visible, 'a2', 1), 'b1');
      expect(stepSession(folded.all, folded.visible, 'a2', -1), 'p');
    });
  });

  group('sessions calling for you', () {
    final waiting = make('w', {
      'projectId': 'b',
      'createdAt': now - 5 * hour,
      'activity': {
        'attention': {'at': now, 'kind': 'notify', 'title': 'Permission needed'},
      },
    });
    final done = make('d', {
      'createdAt': now - 6 * hour,
      'cli': {'state': 'idle', 'since': now - 10},
      'seenAt': now - 100,
    });
    final idleNotice = make('n', {
      'activity': {
        'attention': {'at': now, 'kind': 'notify', 'message': 'Claude is waiting for your input'},
      },
    });
    final sessions = [a1, done, waiting, idleNotice];

    test('counts permission prompts and unseen replies, not the idle notice', () {
      expect(calling(waiting), isTrue);
      expect(calling(done), isTrue);
      expect(calling(idleNotice), isFalse);
      expect(
        calling(
          make('x', {
            'cli': {'state': 'waiting', 'since': now},
          }),
        ),
        isTrue,
      );
    });

    test('walks them in sidebar order and wraps around, skipping the current one', () {
      final rows = navOrder(state(sessions, collapsed: ['b'])).all;
      // 收起的資料夾裡的也算。
      expect(ids(rows), ['d', 'a1', 'n', 'w']);
      expect(nextCalling(rows, 'a1', 1), 'w');
      expect(nextCalling(rows, 'd', 1), 'w');
      expect(nextCalling(rows, 'w', 1), 'd');
      expect(nextCalling(rows, 'a1', -1), 'd');
      expect(nextCalling(rows, null, 1), 'd');
      expect(nextCalling(rows, null, -1), 'w');
      expect(nextCalling([a1, done], 'd', 1), isNull);
    });
  });

  group('recently opened', () {
    test('moves the latest to the front and keeps the list short', () {
      expect(rememberRecent(['a', 'b', 'c'], 'c'), ['c', 'a', 'b']);
      expect(rememberRecent(['a', 'b'], 'z', 2), ['z', 'a']);
    });

    test('sorts by when you last opened them, the current one last', () {
      final fresh = make('fresh', {
        'activity': {'lastOutputAt': now},
      });
      final stale = make('stale', {
        'activity': {'lastOutputAt': now - hour},
      });
      final list = ids(byRecent([fresh, stale, a1, a2], ['a1', 'a2'], 'a1'));
      expect(list, ['a2', 'fresh', 'stale', 'a1']);
    });
  });
}
