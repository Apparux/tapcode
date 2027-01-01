// GitHub Issues 面板搜尋／狀態篩選／不可用提示，以及新會話頁「从 Issue 开始」自動開啟 Worktree 並填入提示詞測試。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/github_issues.dart';
import 'package:tap_code/logic/worktree.dart' show worktreeNameProblem;
import 'package:tap_code/pages/github_issues_sheet.dart';
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/state/prefs.dart';

import 'pages_fakes.dart';

void main() {
  setUp(clearDraftCaches);

  tearDown(clearDraftCaches);

  group('Issue Worktree 名稱與提示詞純邏輯', () {
    test('issueWorktreeSlug 擷取 ASCII 詞組、截斷至 32 字元並相容多方案 -a/-b 後綴', () {
      expect(issueWorktreeSlug(42, 'Fix login timeout!'), 'issue-42-fix-login-timeout');
      expect(issueWorktreeSlug(108, '純中文標題沒有英文單詞'), 'issue-108');

      final longSlug = issueWorktreeSlug(
        9999,
        'Refactor authentication middleware and session token refresh pipeline thoroughly',
      );
      expect(longSlug.length, lessThanOrEqualTo(32));
      expect(worktreeNameProblem(longSlug), isNull);
      expect(worktreeNameProblem('$longSlug-a'), isNull);
    });

    test('formatIssueSessionPrompt 與 applyIssuePromptToDraft 支援截斷超長正文、替換未改動模板與換行附加', () {
      final issue = GitHubIssue(
        number: 42,
        title: 'Fix login timeout',
        body: 'Steps to reproduce:\n1. Sign in\n2. Wait 5m',
        url: 'https://github.com/acme/demo/issues/42',
        state: 'open',
      );
      final prompt = formatIssueSessionPrompt(issue);
      expect(
        prompt,
        '请处理 GitHub Issue #42：Fix login timeout\n'
        '链接：https://github.com/acme/demo/issues/42\n\n'
        'Steps to reproduce:\n1. Sign in\n2. Wait 5m',
      );

      final first = applyIssuePromptToDraft('', prompt);
      expect(first, prompt);
      final issue2 = GitHubIssue(
        number: 43,
        title: 'Add dark theme',
        body: '',
        url: 'https://github.com/acme/demo/issues/43',
        state: 'open',
      );
      final prompt2 = formatIssueSessionPrompt(issue2);
      // 未手改前一個 Issue 模板時，重新選取另一個 Issue 直接替換。
      expect(applyIssuePromptToDraft(first, prompt2, previousIssuePrompt: prompt), prompt2);
      // 已有手寫草稿時換行附加。
      expect(applyIssuePromptToDraft('请先阅读架构说明。', prompt2, previousIssuePrompt: prompt), '请先阅读架构说明。\n\n$prompt2');

      final huge = GitHubIssue(
        number: 7,
        title: 'Huge log',
        body: 'x' * 5000,
        url: 'https://github.com/acme/demo/issues/7',
        state: 'open',
      );
      expect(formatIssueSessionPrompt(huge), contains('…'));
      expect(formatIssueSessionPrompt(huge).runes.length, lessThan(4200));
    });
  });

  testWidgets('GitHubIssuesSheet：狀態篩選、300ms 防抖搜尋、正文展開預覽與不可用原因提示', (tester) async {
    final queries = <String>[];
    var available = true;
    final api = PagesApi({
      'GET /projects/p1/github/issues': (uri, body) {
        queries.add(uri.query);
        if (!available) {
          return {'available': false, 'reason': '未登录 gh 或当前项目未配置 GitHub 远程地址', 'issues': <Object>[]};
        }
        final state = uri.queryParameters['state'] ?? 'open';
        final q = uri.queryParameters['q'] ?? '';
        return {
          'available': true,
          'issues': [
            if (q.isEmpty || 'fix login timeout'.contains(q.toLowerCase()) || q == '42')
              {
                'number': 42,
                'title': 'Fix login timeout',
                'body': 'Detailed reproduction steps for login timeout.',
                'url': 'https://github.com/acme/demo/issues/42',
                'state': state == 'closed' ? 'closed' : 'open',
                'labels': [
                  {'name': 'bug', 'color': 'd73a4a'},
                ],
                'author': 'alice',
                'updatedAt': '2026-11-10T08:00:00Z',
              },
          ],
        };
      },
    });

    await phone1x(tester);
    GitHubIssue? picked;
    await tester.pumpWidget(
      pagesApp(
        Opener(
          open: (context) async {
            picked = await showGitHubIssuesSheet(context, api: api, projectId: 'p1');
          },
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('#42'), findsOneWidget);
    expect(find.text('Fix login timeout'), findsOneWidget);
    expect(find.text('bug'), findsOneWidget);

    // 展開 Issue 正文預覽。
    await tester.tap(find.text('展开内容'));
    await tester.pump();
    expect(find.text('Detailed reproduction steps for login timeout.'), findsOneWidget);

    // 切換至「已关闭」篩選。
    await tester.tap(named('已关闭'));
    await tester.pumpAndSettle();
    expect(queries.last, contains('state=closed'));

    // 輸入搜尋關鍵字：300ms 防抖後才發出帶 q= 的請求。
    final countBeforeSearch = queries.length;
    await tester.enterText(find.byType(EditableText), 'login');
    await tester.pump(const Duration(milliseconds: 150));
    expect(queries.length, countBeforeSearch);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(queries.last, contains('q=login'));

    // 點擊「以此建立会话」傳回選中的 Issue。
    await tester.tap(find.text('以此建立会话'));
    await tester.pumpAndSettle();
    expect(picked?.number, 42);

    // 不可用狀態展示清楚說明。
    available = false;
    await tester.pumpWidget(
      pagesApp(
        Opener(
          key: const ValueKey('unavailable'),
          open: (context) => showGitHubIssuesSheet(context, api: api, projectId: 'p1'),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('未登录 gh 或当前项目未配置 GitHub 远程地址'), findsOneWidget);
  });

  testWidgets('新會話頁（NewDraft）：點擊「从 Issue 开始」選取 Issue 後自動開啟 Worktree、帶入合法名稱並填入提示詞且不自動送出', (tester) async {
    final api = PagesApi({
      'GET /agents/claude/models': (uri, body) => {
        'models': [
          {'id': 'default', 'name': 'Default', 'efforts': <Object>[]},
        ],
        'default': {'model': null, 'speed': null},
      },
      'GET /projects/p1/worktree/bases': (uri, body) => {
        'repo': true,
        'branch': 'main',
        'branches': ['main', 'develop'],
        'commits': true,
      },
      'GET /projects/p1/worktree/setup': (uri, body) => {
        'config': {
          'link': ['node_modules'],
          'copy': ['.env'],
          'setup': <String>[],
        },
        'candidates': {
          'link': ['node_modules'],
          'copy': ['.env'],
        },
        'trusted': true,
        'commandsHash': 'h1',
      },
      'GET /projects/p1/github/issues': (uri, body) => {
        'available': true,
        'issues': [
          {
            'number': 42,
            'title': 'Fix login timeout',
            'body': 'Session expires prematurely after 60s.',
            'url': 'https://github.com/acme/demo/issues/42',
            'state': 'open',
            'labels': [
              {'name': 'bug', 'color': 'd73a4a'},
            ],
            'author': 'alice',
            'updatedAt': '2026-11-10T08:00:00Z',
          },
        ],
      },
      'GET /history': (uri, body) => {'items': <Object>[], 'more': false},
      'GET /plugins/lang-convert/settings': (uri, body) => {'settings': <String, Object>{}},
    });
    final workspace = PagesWorkspace(api, capabilities: const {'githubIssues': true, 'worktreeSetup': true});

    final draftText = TextEditingController();
    addTearDown(draftText.dispose);
    final draftConfig = DraftConfig();

    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        NewDraft(
          workspace: workspace,
          text: draftText,
          agent: 'claude',
          projectId: 'p1',
          waiting: 0,
          config: draftConfig,
          prefs: Prefs.memory(),
          onMenu: () {},
          onCreated: (_, {initialPrompt, localProject}) {},
          onMissing: (_) {},
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('从 Issue 开始'), findsOneWidget);
    await tester.tap(named('从 Issue 开始'));
    await tester.pumpAndSettle();

    expect(find.text('Fix login timeout'), findsOneWidget);
    await tester.tap(find.text('以此建立会话'));
    await tester.pumpAndSettle();

    // Worktree 已自動啟用，環境準備摘要可見，提示詞已寫入輸入框且未自動建立會話。
    expect(draftConfig.worktreeOn, isTrue);
    expect(draftConfig.worktreeName, 'issue-42-fix-login-timeout');
    expect(draftText.text, contains('请处理 GitHub Issue #42：Fix login timeout'));
    expect(draftText.text, contains('Session expires prematurely after 60s.'));
    expect(find.textContaining('环境准备'), findsOneWidget);
    expect(api.sent('POST', '/sessions'), isEmpty);

    await tester.pumpWidget(const SizedBox());
    workspace.dispose();
  });
}
