// 統籌對話頁的團隊工作膠囊純函式：批次階段、這批驗證的通過數（只算統籌的、換快照重算、沿用結果、內容雜湊），
// 膠囊的文字、舊後端沒有 batches。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_pill.dart';
import 'package:tap_code/state/teams.dart';

import 'pages_fakes.dart';
import 'test_now.dart';

int get _now => testNow;

Map<String, Object?> _member(String sid, String name, {String role = 'member', String live = 'idle', int order = 1}) =>
    {
      'sessionId': sid,
      'displayName': name,
      'role': role,
      'useWorktree': role != 'leader',
      'sortOrder': order,
      'agent': 'claude',
      'status': 'running',
      'liveState': live,
    };

Map<String, Object?> _batch(
  String id,
  String title,
  String status, {
  int updatedAt = 0,
  int startedAt = 0,
  int? integratingAt,
}) => {
  'id': id,
  'teamId': 'team_1',
  'title': title,
  'status': status,
  'startedAt': startedAt,
  'updatedAt': updatedAt,
  'integratingAt': ?integratingAt,
};

TeamSummary _team({
  List<Map<String, Object?>> members = const [],
  List<Map<String, Object?>>? batches,
  int verifyRunning = 0,
  int verifyQueued = 0,
}) => TeamSummary.fromJson({
  'id': 'team_1',
  'name': '核心开发组',
  'projectId': 'p1',
  'status': 'active',
  'createdAt': _now - 100000,
  'updatedAt': _now,
  'stats': {'totalTasks': 3, 'doneTasks': 1, 'verifyRunning': verifyRunning, 'verifyQueued': verifyQueued},
  'members': [_member('s_lead', '统筹', role: 'leader', live: 'idle', order: 0), ...members],
  'batches': ?batches,
});

Map<String, Object?> _job(
  String name,
  String status,
  String commit,
  int queuedAt, {
  List<String> requesters = const [],
  String? hash,
  int? finishedAt,
  int? requestedAt,
  Map<String, int>? requests,
}) => {
  'jobId': '$name-$commit-$queuedAt',
  'name': name,
  'status': status,
  'commit': commit,
  'contentHash': ?hash,
  'requesters': requesters,
  'queuedAt': queuedAt,
  'finishedAt': ?finishedAt,
  'requestedAt': ?requestedAt,
  'requests': ?requests,
};

TeamVerifyReport _report(List<Map<String, Object?>> jobs) => TeamVerifyReport.fromJson({
  'verify': [
    for (final name in ['后端测试', 'Flutter 整套测试', 'Flutter 网页版']) {'name': name, 'command': 'true', 'group': 'g'},
  ],
  'jobs': jobs,
});

/// 改成整合中的那一批（一分鐘前改的）。
Map<String, Object?> get integrating =>
    _batch('B2', '画面', 'integrating', updatedAt: _now - 60000, startedAt: _now - 600000);

void main() {
  test('没有批次：只有成员工作中、只有验证、两者都有；没有活动时是 null', () {
    expect(teamPillState(_team()), isNull);
    // 等你批准的成員不算工作中（狀態列另有「N 待处理」）；統籌自己不算。
    expect(teamPillState(_team(members: [_member('s_be', '后端', live: 'waiting_approval')])), isNull);
    final one = teamPillState(_team(members: [_member('s_be', '后端', live: 'running')]))!;
    expect(one.text, '1 位成员工作中');
    expect(one.busy, isTrue);
    expect(one.title, isNull);
    expect(teamPillState(_team(verifyRunning: 1))!.text, '验证 1 项进行中');
    final both = teamPillState(
      _team(
        members: [
          _member('s_be', '后端', live: 'running'),
          _member('s_fe', '前端', live: 'running', order: 2),
        ],
        verifyQueued: 2,
      ),
    )!;
    expect(both.text, '2 位成员工作中 · 验证 2 项进行中');
    expect(both.label, '团队工作：2 位成员工作中 · 验证 2 项进行中');
  });

  test('旧后端没有 batches：照成员与验证写，不出错', () {
    final team = _team(members: [_member('s_be', '后端', live: 'running')]);
    expect(team.batches, isEmpty);
    expect(team.openBatches, isEmpty);
    expect(teamPillNeedsVerify(team), isFalse);
    expect(teamPillState(team)!.text, '1 位成员工作中');
  });

  test('开发中：有成员工作中时接人数、转圈；没有人工作时静止', () {
    final batches = [_batch('B1', '设计与数据', 'running', updatedAt: _now - 1000)];
    final busy = teamPillState(
      _team(
        members: [_member('s_be', '后端', live: 'running')],
        batches: batches,
      ),
    )!;
    expect(busy.title, 'B1 设计与数据');
    expect(busy.detail, '开发中 · 1 位成员工作中');
    expect(busy.phase, TeamBatchPhase.developing);
    expect(busy.busy, isTrue);
    final still = teamPillState(_team(batches: batches))!;
    expect(still.text, 'B1 设计与数据 · 开发中');
    expect(still.busy, isFalse);
    // 已合入、已取消的批次（詳情帶全部）不算未結束。
    expect(teamPillState(_team(batches: [_batch('B9', '旧的', 'merged'), _batch('B8', '取消的', 'cancelled')])), isNull);
  });

  test('整合中：还没有验证时写「整合中」，批次开始之前的验证不算', () {
    final team = _team(batches: [integrating]);
    expect(teamPillNeedsVerify(team), isTrue);
    expect(teamPillState(team)!.detail, '整合中');
    // 批次開始之前跑完的（上一批的）不算。
    final before = _report([_job('后端测试', 'passed', 'aaa', _now - 900000, finishedAt: _now - 800000)]);
    expect(teamBatchVerify(teamBatch(team), before).snapshot, isNull);
    expect(teamPillState(team, verify: before)!.detail, '整合中');
  });

  test('成员自己跑的验证不算这批的；统筹与成员要求同一份快照的工作算', () {
    final team = _team(batches: [integrating]);
    final report = _report([
      for (final name in ['后端测试', 'Flutter 整套测试', 'Flutter 网页版'])
        _job(name, 'passed', 'integ', _now - 50000, requesters: ['s_lead'], finishedAt: _now - 40000),
      // 成員返工時跑一次網頁版建置（自己的分支，比較新、失敗）：不算。
      _job('Flutter 网页版', 'failed', 'member', _now - 20000, requesters: ['s_fe'], finishedAt: _now - 10000),
    ]);
    expect(teamPillState(team, verify: report)!.detail, '待合入');
    // 後端相同內容把統籌併進成員排的工作：要求者兩個都有，算統籌的。
    final shared = _report([
      _job('后端测试', 'passed', 'integ', _now - 50000, requesters: ['s_fe', 's_lead'], finishedAt: _now - 40000),
      _job('Flutter 整套测试', 'running', 'integ', _now - 30000, requesters: ['s_lead']),
    ]);
    expect(teamBatchVerify(teamBatch(team), shared, isLeader: teamLeaderSession(team)).passed, 1);
    expect(teamPillState(team, verify: shared)!.detail, '整合验证 1/3');
    // 只有成員跑過：照「整合中」。
    final memberOnly = _report([
      _job('Flutter 网页版', 'running', 'member', _now - 20000, requesters: ['s_fe']),
    ]);
    expect(teamPillState(team, verify: memberOnly)!.detail, '整合中');
  });

  test('全部沿用、改了标题之后都还是「待合入」（对照最近一次的时间与批次开始，不对照 updatedAt）', () {
    // 統籌先在開發中排了驗證（排隊時間比改成整合中早），改成整合中後再要求，全部沿用既有的工作（排隊時間不變）。
    final jobs = [
      for (final name in ['后端测试', 'Flutter 整套测试', 'Flutter 网页版'])
        _job(name, 'passed', 'c4', _now - 300000, requesters: ['s_lead'], finishedAt: _now - 200000),
    ];
    expect(teamPillState(_team(batches: [integrating]), verify: _report(jobs))!.detail, '待合入');
    // 整合中改了標題：updatedAt 更新到現在，結果照舊。
    final renamed = _batch('B2', '画面（改名）', 'integrating', updatedAt: _now, startedAt: _now - 600000);
    expect(teamPillState(_team(batches: [renamed]), verify: _report(jobs))!.text, 'B2 画面（改名） · 待合入');
  });

  test('只改提交说明后只重跑一项，其他沿用的项目照内容杂凑算同一份快照', () {
    final team = _team(batches: [integrating]);
    final report = _report([
      _job('后端测试', 'passed', 'old', _now - 50000, requesters: ['s_lead'], hash: 'tree1', finishedAt: _now - 45000),
      _job(
        'Flutter 网页版',
        'passed',
        'old',
        _now - 50000,
        requesters: ['s_lead'],
        hash: 'tree1',
        finishedAt: _now - 45000,
      ),
      // 改了提交訊息（提交不同、內容相同），--rerun 整套測試。
      _job(
        'Flutter 整套测试',
        'passed',
        'new',
        _now - 20000,
        requesters: ['s_lead'],
        hash: 'tree1',
        finishedAt: _now - 5000,
      ),
    ]);
    final progress = teamBatchVerify(teamBatch(team), report, isLeader: teamLeaderSession(team));
    expect(progress, (snapshot: 'tree1', passed: 3, total: 3, active: 0, failed: 0, interrupted: 0));
    expect(teamPillState(team, verify: report)!.detail, '待合入');
  });

  test('最新一次已中断且没有进行中的：验证已中断', () {
    final team = _team(batches: [integrating]);
    final report = _report([
      _job('后端测试', 'passed', 'c5', _now - 50000, finishedAt: _now - 40000),
      _job('Flutter 整套测试', 'interrupted', 'c5', _now - 50000, finishedAt: _now - 30000),
      _job('Flutter 网页版', 'passed', 'c5', _now - 50000, finishedAt: _now - 40000),
    ]);
    final state = teamPillState(team, verify: report)!;
    expect(state.detail, '验证已中断');
    expect(state.phase, TeamBatchPhase.interrupted);
    expect(state.busy, isFalse);
  });

  group('新后端照批次的整合时刻与统筹的要求时刻', () {
    // B2 十分鐘前開始、一分鐘前改成整合中。
    Map<String, Object?> b2() => _batch(
      'B2',
      '画面',
      'integrating',
      updatedAt: _now - 60000,
      startedAt: _now - 600000,
      integratingAt: _now - 60000,
    );
    List<Map<String, Object?>> three(
      String commit,
      String status, {
      required int queuedAt,
      required Map<String, int> requests,
      int? finishedAt,
    }) => [
      for (final name in ['后端测试', 'Flutter 整套测试', 'Flutter 网页版'])
        _job(
          name,
          status,
          commit,
          queuedAt,
          requesters: requests.keys.toList(),
          finishedAt: finishedAt,
          requests: requests,
        ),
    ];

    test('先排验证再改成整合中：正在执行时显示进度，全部通过后待合入', () {
      final team = _team(batches: [b2()]);
      final at = _now - 70000;
      final jobs = three('queued-first', 'queued', queuedAt: at, requests: {'s_lead': at});
      for (final status in ['queued', 'running', 'passed']) {
        final report = _report([
          for (final job in jobs)
            {
              ...job,
              'status': status,
              // 完成時間剛好等於整合時刻也算。
              if (status == 'passed') 'finishedAt': _now - 60000,
            },
        ]);
        expect(teamPillState(team, verify: report)!.detail, status == 'passed' ? '待合入' : '整合验证 0/3');
      }
    });

    test('批次有整合时刻但验证没有逐人时刻：依整体要求时刻，再退回排队时刻', () {
      final team = _team(batches: [b2()]);
      final report = _report([
        // 這筆工作排在前一批，但統籌在本批整合中再次要求。
        _job(
          '后端测试',
          'passed',
          'reuse',
          _now - 700000,
          requesters: ['s_lead'],
          requestedAt: _now - 20000,
          finishedAt: _now - 650000,
        ),
        // 這筆只有排隊時間，排在本批內、整合開始時仍在跑。
        _job('后端测试', 'running', 'queued', _now - 70000, requesters: ['s_lead']),
      ]);
      expect(teamBatchVerify(teamBatch(team), report).snapshot, 'reuse');
      expect(
        teamBatchVerify(
          teamBatch(team),
          TeamVerifyReport.fromJson({
            'jobs': [
              _job('后端测试', 'running', 'queued', _now - 70000, requesters: ['s_lead']),
            ],
          }),
        ).snapshot,
        'queued',
      );
    });

    test('沿用验证只推团队摘要，统筹胶囊重读清单且不拉取时间线', () async {
      const path = '/teams/team_1';
      final finish = _now - 90000;
      var requested = _now - 100000;
      Map<String, dynamic> summaryJson(int revision, int verifyRequestRevision) => {
        'id': 'team_1',
        'revision': revision,
        'verifyRequestRevision': verifyRequestRevision,
        'batches': [b2()],
        'members': [_member('s_lead', '统筹', role: 'leader')],
      };
      TeamSummary summary(int revision, int verifyRequestRevision) =>
          TeamSummary.fromJson(summaryJson(revision, verifyRequestRevision));
      final api = PagesApi({
        'GET $path': (_, _) => summaryJson(1, 0),
        'GET $path/verify': (_, _) => {
          'jobs': three(
            'cached',
            'passed',
            queuedAt: _now - 100000,
            requests: {'s_lead': requested},
            finishedAt: finish,
          ),
        },
      });
      final space = PagesSpace(api);
      addTearDown(space.dispose);
      space.teams = [summary(1, 0)];
      final pill = TeamController(space: space, teamId: 'team_1')..watchVerify = true;
      final list = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(pill.dispose);
      addTearDown(list.dispose);
      await pill.loadVerify();
      await list.loadVerify();
      expect(teamPillState(pill.summary!, verify: pill.verify)!.detail, '整合中');

      space.putTeam(summary(2, 0));
      expect(api.sent('GET', '$path/verify'), hasLength(2));
      requested = _now - 30000;
      space.putTeam(summary(3, 1));
      await Future<void>.delayed(Duration.zero);
      expect(api.sent('GET', '$path/verify'), hasLength(3));
      expect(api.sent('GET', path), hasLength(1)); // 只有建立控制器時的讀取。
      expect(teamPillState(pill.summary!, verify: pill.verify)!.detail, '待合入');

      // 開發階段不立即重讀；後來開始監看整合進度時補讀快取缺的要求時刻。
      pill.watchVerify = false;
      requested += 1;
      space.putTeam(summary(4, 2));
      expect(api.sent('GET', '$path/verify'), hasLength(3));
      pill.watchVerify = true;
      await Future<void>.delayed(Duration.zero);
      expect(api.sent('GET', '$path/verify'), hasLength(4));
      expect(pill.verify!.jobs.first.requests['s_lead'], requested);
    });

    test('前一批的验证在这一批开始前排入、开始后才完成：改成整合中之后仍是「整合中」', () {
      final team = _team(batches: [b2()]);
      // B1 的驗證：B2 開始之前排入，B2 開始之後才跑完（全過、失敗、還在跑都一樣不算）。
      for (final status in ['passed', 'failed', 'running']) {
        final report = _report(
          three(
            'b1',
            status,
            queuedAt: _now - 700000,
            requests: {'s_lead': _now - 700000},
            finishedAt: status == 'running' ? null : _now - 120000,
          ),
        );
        expect(teamPillState(team, verify: report)!.detail, '整合中', reason: status);
      }
    });

    test('前一批返工的验证在这一批开始后、改成整合中前排入：不算这一批；开发期间的验证也不算', () {
      final team = _team(batches: [b2()]);
      final report = _report(
        three(
          'b1-rework',
          'passed',
          queuedAt: _now - 300000,
          requests: {'s_lead': _now - 300000},
          finishedAt: _now - 200000,
        ),
      );
      expect(teamBatchVerify(teamBatch(team), report, isLeader: teamLeaderSession(team)).snapshot, isNull);
      expect(teamPillState(team, verify: report)!.detail, '整合中');
    });

    test('旧快照在新快照排入之后才完成：不跳回旧快照', () {
      final team = _team(batches: [b2()]);
      final report = _report([
        // 舊快照：改成整合中之後先排，最後才跑完（失敗）。
        ...three('old', 'failed', queuedAt: _now - 50000, requests: {'s_lead': _now - 50000}, finishedAt: _now - 1000),
        // 新快照：之後才排，還在跑。
        ...three('new', 'running', queuedAt: _now - 30000, requests: {'s_lead': _now - 30000}),
      ]);
      final progress = teamBatchVerify(teamBatch(team), report, isLeader: teamLeaderSession(team));
      expect(progress.snapshot, 'new');
      expect(teamPillState(team, verify: report)!.detail, '整合验证 0/3');
    });

    test('改成整合中之后重新要求、全部沿用：要求时刻更新，算进来并可达「待合入」', () {
      final team = _team(batches: [b2()]);
      final report = _report(
        three('dev', 'passed', queuedAt: _now - 400000, finishedAt: _now - 350000, requests: {'s_lead': _now - 20000}),
      );
      expect(teamPillState(team, verify: report)!.detail, '待合入');
    });

    test('成员后来要求同一份内容不会把统筹的时刻往后推；统筹从未要求的快照不算', () {
      final team = _team(batches: [b2()]);
      final report = _report([
        ...three(
          'integ',
          'passed',
          queuedAt: _now - 40000,
          finishedAt: _now - 30000,
          requests: {'s_lead': _now - 40000},
        ),
        // 成員的分支：改成整合中之後才排，只有成員要求。
        _job(
          'Flutter 网页版',
          'failed',
          'member',
          _now - 10000,
          requesters: ['s_fe'],
          finishedAt: _now - 5000,
          requests: {'s_fe': _now - 10000},
        ),
      ]);
      expect(teamPillState(team, verify: report)!.detail, '待合入');
      // 同一份內容後來成員也要求了（時刻較晚）：統筹那一次的時刻不變，仍是這一份。
      final shared = _report(
        three(
          'integ',
          'passed',
          queuedAt: _now - 40000,
          finishedAt: _now - 30000,
          requests: {'s_lead': _now - 40000, 's_fe': _now - 1000},
        ),
      );
      expect(teamBatchVerify(teamBatch(team), shared, isLeader: teamLeaderSession(team)).snapshot, 'integ');
    });

    test('从页面要求的验证算统筹的；休假结束、代理席位封存后，它当时排的验证仍算', () {
      final team = TeamSummary.fromJson({
        'id': 'team_1',
        'name': '核心开发组',
        'projectId': 'p1',
        'status': 'active',
        'stats': {'totalTasks': 1, 'doneTasks': 0},
        'members': [
          _member('s_lead', '统筹', role: 'leader', order: 0),
          {..._member('s_dep', '代理统筹', order: 1), 'leadershipSeat': 'deputy', 'leadershipSeatArchived': true},
        ],
        'batches': [b2()],
      });
      final deputy = _report(
        three('dep', 'passed', queuedAt: _now - 30000, finishedAt: _now - 20000, requests: {'s_dep': _now - 30000}),
      );
      expect(teamPillState(team, verify: deputy)!.detail, '待合入');
      final page = _report(
        three('page', 'passed', queuedAt: _now - 30000, finishedAt: _now - 20000, requests: {'page': _now - 30000}),
      );
      expect(teamPillState(team, verify: page)!.detail, '待合入');
    });
  });

  test('旧后端（批次没有整合时刻）：快照里统筹最早一次排入不早于批次开始才属于这一批', () {
    final team = _team(batches: [integrating]);
    final report = _report([
      // 這份快照統筹在批次開始之前就排過一次（前一批的），之後又排：不屬於這一批。
      _job('后端测试', 'passed', 'b1', _now - 900000, requesters: ['s_lead'], finishedAt: _now - 850000),
      _job('Flutter 整套测试', 'passed', 'b1', _now - 30000, requesters: ['s_lead'], finishedAt: _now - 20000),
    ]);
    expect(teamPillState(team, verify: report)!.detail, '整合中');
    // 統籌在批次開始後排的另一份快照：取它。
    final later = _report([
      ...[
        for (final name in ['后端测试', 'Flutter 整套测试', 'Flutter 网页版'])
          _job(name, 'passed', 'b2', _now - 40000, requesters: ['s_lead'], finishedAt: _now - 30000),
      ],
      _job('后端测试', 'failed', 'b1', _now - 900000, requesters: ['s_lead'], finishedAt: _now - 10000),
    ]);
    expect(teamPillState(team, verify: later)!.detail, '待合入');
  });

  test('整合验证 1/3：同一份快照通过 1 项、2 项在跑或排队', () {
    final team = _team(batches: [integrating], verifyRunning: 1, verifyQueued: 1);
    final report = _report([
      _job('后端测试', 'passed', 'c1', _now - 50000),
      _job('Flutter 整套测试', 'running', 'c1', _now - 50000),
      _job('Flutter 网页版', 'queued', 'c1', _now - 50000),
    ]);
    final progress = teamBatchVerify(teamBatch(team), report);
    expect(progress, (snapshot: 'c1', passed: 1, total: 3, active: 2, failed: 0, interrupted: 0));
    final state = teamPillState(team, verify: report)!;
    expect(state.text, 'B2 画面 · 整合验证 1/3');
    expect(state.phase, TeamBatchPhase.verifying);
    expect(state.busy, isTrue);
  });

  test('换快照重算：统筹补了提交重跑，以新的那份为准；同一份快照先前沿用的结果也算', () {
    final team = _team(batches: [integrating], verifyRunning: 1);
    final report = _report([
      // 舊快照：三項都跑過、一項失敗。
      _job('后端测试', 'passed', 'old', _now - 50000),
      _job('Flutter 整套测试', 'failed', 'old', _now - 50000),
      _job('Flutter 网页版', 'passed', 'old', _now - 50000),
      // 新快照：後端測試沿用了改成整合中之前就有的結果（排隊時間較早），整套測試在跑。
      _job('后端测试', 'passed', 'new', _now - 200000),
      _job('Flutter 整套测试', 'running', 'new', _now - 10000),
    ]);
    final progress = teamBatchVerify(teamBatch(team), report);
    expect(progress, (snapshot: 'new', passed: 1, total: 3, active: 1, failed: 0, interrupted: 0));
    expect(teamPillState(team, verify: report)!.detail, '整合验证 1/3');
  });

  test('全部通过：待合入，静止；失败后重跑通过的只看最新一次', () {
    final team = _team(batches: [integrating]);
    final report = _report([
      _job('后端测试', 'passed', 'c2', _now - 50000),
      _job('Flutter 整套测试', 'failed', 'c2', _now - 50000),
      _job('Flutter 整套测试', 'passed', 'c2', _now - 30000),
      _job('Flutter 网页版', 'passed', 'c2', _now - 50000),
    ]);
    final state = teamPillState(team, verify: report)!;
    expect(state.text, 'B2 画面 · 待合入');
    expect(state.phase, TeamBatchPhase.ready);
    expect(state.busy, isFalse);
  });

  test('有项目未通过：验证未通过', () {
    final team = _team(batches: [integrating]);
    final report = _report([
      _job('后端测试', 'passed', 'c3', _now - 50000),
      _job('Flutter 整套测试', 'failed', 'c3', _now - 50000),
      _job('Flutter 网页版', 'passed', 'c3', _now - 50000),
    ]);
    final state = teamPillState(team, verify: report)!;
    expect(state.text, 'B2 画面 · 验证未通过');
    expect(state.phase, TeamBatchPhase.failed);
    expect(state.verify?.failed, 1);
  });

  test('两批同时未结束：整合中的优先、其次最近更新的，后面接「另有 1 批」', () {
    final team = _team(
      members: [_member('s_be', '后端', live: 'running')],
      batches: [
        _batch('B1', '设计与数据', 'running', updatedAt: _now - 300000),
        integrating,
      ],
    );
    final state = teamPillState(team)!;
    expect(state.title, 'B2 画面');
    expect(state.detail, '整合中 · 另有 1 批');
    expect(state.moreBatches, 1);
    // 有成員工作中照樣轉圈。
    expect(state.busy, isTrue);
    // 進行中的那一批剛改過（比整合中的新），仍優先顯示整合中的那一批。
    final newer = teamPillState(
      _team(
        batches: [
          _batch('B3', '新的一批', 'running', updatedAt: _now),
          integrating,
        ],
      ),
    )!;
    expect(newer.title, 'B2 画面');
    expect(newer.detail, '整合中 · 另有 1 批');
  });

  test('摘要带 batches 时比较两份摘要会看批次', () {
    final a = _team(batches: [integrating]);
    final b = _team(
      batches: [_batch('B2', '画面', 'running', updatedAt: _now - 60000, startedAt: _now - 600000)],
    );
    expect(a == b, isFalse);
    expect(a == _team(batches: [integrating]), isTrue);
    expect(a.withServer('srv').batches, a.batches);
  });
}

/// 摘要裡唯一的那一批。
TeamBatch teamBatch(TeamSummary team) => team.openBatches.single;
