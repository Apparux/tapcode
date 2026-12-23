// 新會話首頁的純邏輯（lib/logic/new_draft.dart）。網頁端這些是 NewDraft.tsx 裡的閉包、沒有 vitest 的案例；預期值照
// 網頁端的程式寫。另外有 lib/logic/worktree.dart 的 sessionWorkPath（網頁端也沒有它的測試）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/index.dart';
import 'package:tap_code/logic/new_draft.dart';
import 'package:tap_code/logic/new_session.dart' show HistoryItem;
import 'package:tap_code/logic/plans.dart';
import 'package:tap_code/logic/worktree.dart';

/// 那台 /info 的 CLI：Claude Code 兩組配置（預設是「中转站」：Opus、Max），Codex 一組。
final agents = <String, Json>{
  'claude': {
    'id': 'claude',
    'available': true,
    'defaultProfile': 'relay',
    'profiles': [
      {'id': 'default', 'name': '默认'},
      {
        'id': 'relay',
        'name': '中转站',
        'env': ['ANTHROPIC_BASE_URL'],
        'model': 'opus',
        'effort': 'max',
        'mode': 'plan',
      },
    ],
  },
  'codex': {
    'id': 'codex',
    'available': true,
    'defaultProfile': 'default',
    'profiles': [
      {'id': 'default', 'name': '默认'},
    ],
  },
};

Json? book(String? id) => agents[id];

/// Codex 的模型清單：gpt-a 有 low、ultra 與快速模式，gpt-b 只有 medium。
const codexList = AgentModels(
  models: [
    AgentModel(
      id: 'gpt-a',
      name: 'GPT-A',
      efforts: [(id: 'low', description: null), (id: 'ultra', description: null)],
      defaultEffort: 'low',
      speeds: [AgentSpeed(id: 'priority', name: 'Fast')],
    ),
    AgentModel(id: 'gpt-b', name: 'GPT-B', efforts: [(id: 'medium', description: null)], defaultEffort: 'medium'),
  ],
  defaults: AgentDefaults(model: 'gpt-b'),
);

/// Claude Code 的模型清單：只有 Opus 能開快速模式。
const claudeList = AgentModels(
  models: [
    AgentModel(id: 'default', name: 'Default (recommended)', description: 'Sonnet 5.5 · Efficient'),
    AgentModel(
      id: 'opus',
      name: 'Opus',
      description: 'Opus 5.5 · Best',
      speeds: [AgentSpeed(id: 'fast', name: 'Fast')],
    ),
    AgentModel(id: 'sonnet', name: 'Sonnet', description: 'Sonnet 5.5 · Fast'),
  ],
);

final menus = StartMenus(book: book, listOf: (agent) => agent == 'codex' ? codexList : claudeList);

const choices = ['claude', 'codex'];

HistoryItem item(String id, {String? project, String cwd = '/srv/web', int at = 0, String? tap, String? title}) =>
    HistoryItem(
      agent: 'claude',
      agentSessionId: id,
      cwd: cwd,
      title: title,
      updatedAt: at,
      projectId: project,
      tapSessionId: tap,
    );

Session session(String id, {String? agentSessionId, int? hiddenAt}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': id,
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'agentSessionId': ?agentSessionId,
  'hiddenAt': ?hiddenAt,
});

void main() {
  group('方案：每個方案自己的 CLI、配置與開始的設定', () {
    test('沒改過的跟方案 A 一樣；選過、還能選的 CLI 照它', () {
      final setup = DraftSetup()..plans = 2;
      expect(setup.planAgent(0, 'claude', choices), 'claude');
      expect(setup.planAgent(1, 'claude', choices), 'claude');
      setup.pickPlanAgent(1, 'codex');
      expect(setup.planAgent(1, 'claude', choices), 'codex');
      // 方案 A 一律是這一頁的 CLI；選了現在不能選的 CLI（那台找不到了）照方案 A。
      expect(setup.planAgent(0, 'claude', choices), 'claude');
      expect(setup.planAgent(1, 'claude', ['claude']), 'claude');
    });

    test('開始的設定：同一個 CLI 照方案 A 再疊上自己改的；換了 CLI 就作廢，用那個 CLI 的預設', () {
      final setup = DraftSetup()..plans = 2;
      setup.pickPlanStart(0, const StartPatch(mode: 'plan', effort: 'high'), 'claude', choices);
      expect(setup.start, const StartOptions(mode: 'plan', effort: 'high'));
      expect(setup.planStart(1, 'claude', choices), const StartOptions(mode: 'plan', effort: 'high'));
      setup.pickPlanStart(1, const StartPatch(model: 'opus'), 'claude', choices);
      setup.pickPlanStart(1, const StartPatch(effort: 'max'), 'claude', choices);
      expect(setup.planStart(1, 'claude', choices), const StartOptions(mode: 'plan', model: 'opus', effort: 'max'));
      // 方案 A 改了，B 沒改過的那幾項跟著。
      setup.pickPlanStart(0, const StartPatch(mode: 'acceptEdits'), 'claude', choices);
      expect(setup.planStart(1, 'claude', choices).mode, 'acceptEdits');
      setup.pickPlanAgent(1, 'codex');
      expect(setup.planStart(1, 'claude', choices), startDefaults);
      setup.pickPlanStart(1, const StartPatch(model: 'gpt-a'), 'claude', choices);
      expect(setup.planStart(1, 'claude', choices), const StartOptions(model: 'gpt-a'));
    });

    test('配置：沒挑過的，同一個 CLI 照方案 A，換了 CLI 用那個 CLI 預設的；挑過的照它', () {
      final setup = DraftSetup()..plans = 2;
      // 方案 A 沒挑：預設的那一組。
      expect(setup.planProfile(0, 'claude', choices, book), 'relay');
      setup.pickPlanProfile(0, 'default', 'claude', choices);
      expect(setup.profile, 'default');
      expect(setup.planProfile(1, 'claude', choices, book), 'default');
      setup.pickPlanProfile(1, 'relay', 'claude', choices);
      expect(setup.planProfile(1, 'claude', choices, book), 'relay');
      setup.pickPlanAgent(1, 'codex');
      expect(setup.planProfile(1, 'claude', choices, book), 'default');
      // 換了 CLI：開始的設定與配置回到預設。
      setup.resetForAgent();
      expect(setup.profile, isNull);
      expect(setup.start, startDefaults);
    });

    test('添加方案設為選中；移除時後面的往前遞補、選中的跟著；移除統籌回到方案 A', () {
      final setup = DraftSetup();
      setup.addPlan(false);
      expect((setup.plans, setup.selected), (2, 1));
      setup.addPlan(true);
      expect((setup.plans, setup.selected), (3, 2));
      // 最多三個方案。
      setup.addPlan(true);
      expect(setup.plans, 3);
      setup.pickPlanAgent(2, 'codex');
      setup.removePlan(1);
      expect(setup.plans, 2);
      expect(setup.selected, 1);
      expect(setup.planAgents, [null, 'codex', null, null]);
      setup.selected = planLead;
      setup.removePlan(1);
      expect(setup.selected, planLead);
      setup.removeLead();
      expect((setup.lead, setup.selected), (false, 0));
      setup.addLead();
      expect((setup.lead, setup.selected), (true, planLead));
      expect(setup.editing(false), 0);
    });
  });

  group('選單的選項與膠囊上的字', () {
    test('「默认」照那一組配置：審批模式、模型、思考強度', () {
      expect(menus.modeText('claude', 'default', short: true, id: 'relay'), 'Plan mode');
      expect(menus.modeText('claude', 'default', short: true, id: 'default'), '默认');
      expect(menus.modeOptions('claude', 'relay')[0].description, '照配置：Plan mode');
      expect(menus.modelText('claude', 'default', 'relay'), 'Opus');
      expect(menus.modelText('claude', 'default', 'default'), '默认模型');
      final models = menus.modelOptions('claude', 'relay');
      expect(models.first.description, '照配置：Opus');
      expect(models.first.detail, '照配置：Opus');
      expect(models.last.value, 'opusplan');
      // 配置裡沒設模型：照 CLI 自己的清單裡「默认模型」的說明。
      expect(menus.modelOptions('claude', 'default').first.description, 'Sonnet 5.5 · Efficient');
      expect(menus.effortText('claude', startDefaults, 'relay'), 'Max');
      expect(menus.effortText('claude', startDefaults, 'default'), '默认');
      expect(menus.effortText('claude', const StartOptions(effort: 'xhigh'), 'relay'), 'Extra high');
      // Codex：「默认模型」寫照 Codex 的設定；配置裡沒設的照它。
      final codex = menus.modelOptions('codex');
      expect(codex.first.label, '默认模型');
      expect(codex.first.description, '照 Codex 的设置：gpt-b');
    });

    test('換模型：新模型沒有原本那一級時強度回到默认，不能開快速模式時速度也回到默认', () {
      const fast = StartOptions(model: 'gpt-a', effort: 'ultra', speed: 'fast');
      expect(menus.withModel('codex', fast, 'gpt-b'), const StartPatch(model: 'gpt-b', effort: 'auto', speed: 'auto'));
      expect(menus.withModel('codex', fast, 'gpt-a'), const StartPatch(model: 'gpt-a'));
      expect(
        menus.withModel('claude', const StartOptions(effort: 'max'), 'sonnet'),
        const StartPatch(model: 'sonnet', speed: 'auto'),
      );
    });

    test('快速模式的開關：不支援的模型停用；切回 CLI 自己的設定時不帶參數', () {
      final opus = menus.speedToggle('claude', const StartOptions(model: 'opus'));
      expect((opus.checked, opus.disabled), (false, false));
      expect(opus.title, '最多快 2.5 倍，单价更高；仅 Opus。只用于这个会话。');
      expect(opus.change(true), const StartPatch(speed: 'fast'));
      expect(opus.change(false), const StartPatch(speed: 'auto'));
      expect(menus.fastShown('claude', const StartOptions(model: 'opus', speed: 'fast')), true);
      final sonnet = menus.speedToggle('claude', const StartOptions(model: 'sonnet', speed: 'fast'));
      expect((sonnet.checked, sonnet.disabled, sonnet.title), (false, true, '这个模型不支持快速模式'));
      expect(menus.fastShown('claude', const StartOptions(model: 'sonnet', speed: 'fast')), false);
      // Codex 的 gpt-a 預設就是快速（config.toml 沒寫時照模型自己的）：關掉是 standard。
      const defaults = AgentModels(
        models: [
          AgentModel(
            id: 'gpt-x',
            name: 'GPT-X',
            defaultSpeed: 'priority',
            speeds: [AgentSpeed(id: 'priority', name: 'Fast')],
          ),
        ],
      );
      final x = StartMenus(
        book: book,
        listOf: (_) => defaults,
      ).speedToggle('codex', const StartOptions(model: 'gpt-x'));
      expect(x.checked, true);
      expect(x.change(false), const StartPatch(speed: 'standard'));
      expect(x.change(true), const StartPatch(speed: 'auto'));
    });

    test('配置的選單：兩組以上才有；預設的那一組寫（默认），說明是摘要', () {
      expect(menus.profileMenu('codex'), isNull);
      final menu = menus.profileMenu('claude')!;
      expect(menu.current?.id, 'relay');
      expect([for (final item in menu.options) item.label], ['默认', '中转站（默认）']);
      expect(menu.options[0].description, '跟随 CLI 自己的设置');
      expect(menu.options[1].description, 'ANTHROPIC_BASE_URL · Opus · Max · Plan mode');
      expect(menus.profileMenu('claude', 'default')!.current?.id, 'default');
    });

    test('交給統籌的方案說明與方案標籤上的字', () {
      expect(menus.setupText('claude', startDefaults, 'relay'), 'Claude Code（中转站） · Opus · Max');
      expect(menus.setupText('claude', startDefaults, 'default'), 'Claude Code（默认）');
      expect(
        menus.setupText('codex', const StartOptions(model: 'gpt-a', effort: 'ultra', speed: 'fast')),
        'Codex · GPT-A · Ultra · 快速模式',
      );
      expect(menus.planLabel('claude', startDefaults), 'Claude Code');
      expect(menus.planLabel('claude', const StartOptions(model: 'sonnet')), 'Sonnet');
    });
  });

  group('啟動參數與更多选项', () {
    test('啟動參數一行一個，去掉前後的空白；接著最近的對話在最前面', () {
      expect(extraArgs('  --add-dir /data \n\n--verbose\n  '), ['--add-dir /data', '--verbose']);
      expect(
        draftArgs(
          agent: 'claude',
          resume: true,
          start: const StartOptions(model: 'opus'),
          extra: ['--verbose'],
        ),
        ['--continue', '--model', 'opus', '--verbose'],
      );
      expect(draftArgs(agent: 'codex', resume: true, start: startDefaults, extra: const []), ['resume', '--last']);
      expect(draftArgs(agent: 'shell', resume: false, start: startDefaults, extra: ['-l']), ['-l']);
    });

    test('收起時旁邊寫出選了什麼', () {
      expect(chosenSummary(resume: false, worktree: false, worktreeName: '', extra: 0), isEmpty);
      expect(chosenSummary(resume: true, worktree: true, worktreeName: ' wt-1 ', extra: 2), [
        '继续最近的对话',
        'worktree wt-1',
        '2 个启动参数',
      ]);
      expect(chosenSummary(resume: false, worktree: true, worktreeName: '  ', extra: 0), ['worktree …']);
    });

    test('統籌會話的名稱：第一句話的第一行，最多 100 個字', () {
      expect(leadName('\n  登录失败时自动重试 \n超时改成 30 秒'), '统筹：登录失败时自动重试');
      expect(leadName('字' * 120).length, 100);
    });
  });

  group('接着之前的对话', () {
    test('各 CLI 的接成一份，最近的在前；同樣新的照原本的順序', () {
      final merged = mergeHistory([
        [item('a', at: 5), item('b', at: 1)],
        [item('c', at: 5), item('d', at: 9)],
      ]);
      expect([for (final entry in merged) entry.agentSessionId], ['d', 'a', 'c', 'b']);
    });

    test('開著的、隱藏的不列，最多 5 段；首頁只列這個項目（本機的）最近的 4 段', () {
      final history = [
        for (final (index, id) in ['open', 'tap', 'hidden', 'r1', 'r2', 'r3', 'r4', 'r5', 'r6'].indexed)
          item(id, at: 100 - index, project: index.isEven ? 'p1' : null, tap: id == 'tap' ? 's2' : null),
      ];
      final sessions = [
        session('s1', agentSessionId: 'open'),
        session('s2'),
        session('s3', agentSessionId: 'hidden', hiddenAt: 5),
      ];
      final recent = openRecents(history, sessions, null);
      expect([for (final entry in recent) entry.agentSessionId], ['r1', 'r2', 'r3', 'r4', 'r5']);
      const project = Project(id: 'p1', name: 'web', path: '/srv/web');
      expect(
        [for (final entry in draftRecents(recent, project, local: true)) entry.agentSessionId],
        ['r1', 'r2', 'r3', 'r4'],
      );
      // 照項目或目錄對上；其他伺服器的項目不列。
      const other = Project(id: 'p2', name: 'api', path: '/srv/api');
      expect(draftRecents(recent, other, local: true), isEmpty);
      expect(draftRecents(recent, project, local: false), isEmpty);
      expect(draftRecents(recent, null, local: true), isEmpty);
    });

    test('標題：CLI 取的標題，其次是第一句話', () {
      expect(recentTitle(item('a', title: '登录页')), '登录页');
      expect(
        recentTitle(const HistoryItem(agent: 'claude', agentSessionId: 'b', cwd: '/', prompt: '修好它', updatedAt: 0)),
        '修好它',
      );
      expect(recentTitle(item('c')), '未命名对话');
    });
  });

  test('會話實際的工作目錄：還在用的 worktree 裡對應專案的目錄，否則是專案目錄', () {
    const worktree = Worktree(
      name: 'x',
      path: '/p/.tap-code/worktrees/x',
      branch: 'tap/x',
      base: 'main',
      baseCommit: 'abc',
    );
    expect(sessionWorkPath(worktree, '/p'), '/p/.tap-code/worktrees/x');
    const nested = Worktree(
      name: 'x',
      path: '/repo/.tap-code/worktrees/x',
      branch: 'tap/x',
      base: 'main',
      baseCommit: 'abc',
      prefix: 'web',
    );
    expect(sessionWorkPath(nested, '/repo/web'), '/repo/.tap-code/worktrees/x/web');
    const removed = Worktree(name: 'x', path: '/p/x', branch: 'tap/x', base: 'main', baseCommit: 'abc', removedAt: 5);
    expect(sessionWorkPath(removed, '/p'), '/p');
    expect(sessionWorkPath(null, '/p'), '/p');
  });
}
