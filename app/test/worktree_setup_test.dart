// Worktree 環境準備（共享目錄 `link`、複製環境文件 `copy`、信任門控初始化命令 `setup`）的解析、校驗與元件測試。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/worktree_setup.dart';
import 'package:tap_code/pages/actions_sheet.dart';
import 'package:tap_code/pages/session/worktree_setup_note.dart';
import 'package:tap_code/pages/worktree_setup_sheet.dart';

import 'pages_fakes.dart';

void main() {
  group('Worktree 模型與純邏輯校驗', () {
    test('Worktree.fromJson 解析 linked、copied、setupState 與 setupError，缺省時維持安全空值', () {
      final legacy = Worktree.fromJson(const {
        'name': 'feat-a',
        'branch': 'tap/wt-feat-a',
        'path': '/tmp/wt-feat-a',
        'base': 'main',
      });
      expect(legacy.linked, isEmpty);
      expect(legacy.copied, isEmpty);
      expect(legacy.setupState, isNull);
      expect(legacy.setupError, isNull);

      final full = Worktree.fromJson(const {
        'name': 'issue-42',
        'branch': 'tap/wt-issue-42',
        'path': '/tmp/wt-issue-42',
        'base': 'main',
        'linked': ['node_modules', '.venv'],
        'copied': ['.env'],
        'setupState': 'failed',
        'setupError': 'npm ERR! code ELIFECYCLE',
      });
      expect(full.linked, ['node_modules', '.venv']);
      expect(full.copied, ['.env']);
      expect(full.setupState, 'failed');
      expect(full.setupError, 'npm ERR! code ELIFECYCLE');
    });

    test('相對路徑、重疊路徑、單行命令與摘要規則與後端一致', () {
      expect(validateWorktreeSetupPath(''), isNotNull);
      expect(validateWorktreeSetupPath('/etc/passwd'), isNotNull);
      expect(validateWorktreeSetupPath('C:/temp'), isNotNull);
      expect(validateWorktreeSetupPath('../node_modules'), isNotNull);
      expect(validateWorktreeSetupPath('a/./b'), isNotNull);
      expect(validateWorktreeSetupPath('.git/hooks'), isNotNull);
      expect(validateWorktreeSetupPath('.tap-code/local'), isNotNull);
      expect(validateWorktreeSetupPath('node_modules'), isNull);
      expect(validateWorktreeSetupPath('packages/web/.env.local'), isNull);

      expect(validateWorktreeSetupOverlap(const ['node_modules'], const ['node_modules']), isNotNull);
      expect(validateWorktreeSetupOverlap(const ['packages/web'], const ['packages/web/.env']), isNotNull);
      expect(validateWorktreeSetupOverlap(const ['node_modules'], const ['.env']), isNull);

      expect(validateWorktreeSetupCommand(''), isNotNull);
      expect(validateWorktreeSetupCommand('echo a\necho b'), isNotNull);
      expect(validateWorktreeSetupCommand('npm run prepare'), isNull);

      const cfg = WorktreeSetupConfig(link: ['node_modules', 'target'], copy: ['.env'], setup: ['npm run prepare']);
      expect(validateWorktreeSetupConfig(cfg), isNull);
      expect(worktreeSetupSummary(cfg), '共享 2 · 复制 1 · 命令 1');
      expect(worktreeSetupSummary(const WorktreeSetupConfig()), isNull);
    });
  });

  testWidgets('WorktreeSetupSheet：勾選候選晶片、新增自訂路徑與初始化命令、攔截重疊並以 trustSetup 保存', (tester) async {
    var savedBody = <String, dynamic>{};
    final api = PagesApi({
      'GET /projects/p1/worktree/setup': (uri, body) => {
        'config': {'link': <String>[], 'copy': <String>[], 'setup': <String>[]},
        'candidates': {
          'link': ['node_modules', '.venv'],
          'copy': ['.env', '.env.local'],
        },
        'trusted': true,
        'commandsHash': 'h0',
      },
      'PUT /projects/p1/worktree/setup': (uri, body) {
        savedBody = (body! as Map).cast<String, dynamic>();
        return {
          'config': {'link': savedBody['link'], 'copy': savedBody['copy'], 'setup': savedBody['setup']},
          'candidates': {
            'link': ['node_modules', '.venv'],
            'copy': ['.env', '.env.local'],
          },
          'trusted': true,
          'commandsHash': 'h1',
        };
      },
    });

    await phone1x(tester);
    WorktreeSetupState? returned;
    await tester.pumpWidget(
      pagesApp(
        Opener(
          open: (context) async {
            returned = await showWorktreeSetupSheet(context, api: api, projectId: 'p1');
          },
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('共享目录（软链接）'), findsOneWidget);
    expect(find.text('复制环境文件'), findsOneWidget);
    expect(find.text('初始化命令'), findsOneWidget);

    await tester.tap(named('共享目录 node_modules'));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('复制文件 .env'));
    await tester.pump();

    // 在自訂複製框輸入已勾選為共享目錄的路徑，應被重疊規則攔截。
    final fields = find.byType(EditableText);
    await tester.enterText(fields.at(1), 'node_modules');
    await tester.ensureVisible(named('添加复制文件'));
    await tester.tap(named('添加复制文件'));
    await tester.pump();
    expect(find.textContaining('不能重叠'), findsOneWidget);

    // 清空錯誤輸入，改新增自訂共享路徑與一條初始化命令。
    await tester.enterText(fields.at(1), '');
    await tester.enterText(fields.at(0), 'packages/ui/node_modules');
    await tester.tap(named('添加共享目录'));
    await tester.pump();

    await tester.enterText(fields.at(2), 'npm run prepare');
    await tester.tap(named('添加初始化命令'));
    await tester.pump();
    expect(find.text('npm run prepare'), findsOneWidget);

    await tester.ensureVisible(named('保存'));
    await tester.tap(named('保存'));
    await tester.pumpAndSettle();

    expect(savedBody['link'], ['node_modules', 'packages/ui/node_modules']);
    expect(savedBody['copy'], ['.env']);
    expect(savedBody['setup'], ['npm run prepare']);
    expect(savedBody['trustSetup'], isTrue);
    expect(returned?.trusted, isTrue);
    expect(returned?.config.link, ['node_modules', 'packages/ui/node_modules']);
  });

  testWidgets('未授權初始化命令橫幅（WorktreeSetupNote）：查看並允許會帶上 sessionId 呼叫 setup-trust，失敗態可一鍵交給它修', (tester) async {
    Map<String, dynamic>? trustBody;
    var refreshed = 0;
    final filled = <String>[];
    final api = PagesApi({
      'GET /projects/p1/worktree/setup': (uri, body) => {
        'config': {
          'link': ['node_modules'],
          'copy': ['.env'],
          'setup': ['npm run codegen'],
        },
        'candidates': {
          'link': ['node_modules'],
          'copy': ['.env'],
        },
        'trusted': false,
        'commandsHash': 'hash-abc',
      },
      'POST /projects/p1/worktree/setup-trust': (uri, body) {
        trustBody = (body! as Map).cast<String, dynamic>();
        return {'trusted': true, 'setupState': 'ok', 'setupError': null};
      },
    });

    final untrustedSession = pagesSession('s1', {
      'worktree': {
        'name': 'issue-42',
        'branch': 'tap/wt-issue-42',
        'path': '/tmp/wt-issue-42',
        'base': 'main',
        'setupState': 'untrusted',
      },
    });

    var dismissed = false;
    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        StatefulBuilder(
          builder: (context, setState) => Column(
            children: [
              WorktreeSetupNote(
                session: untrustedSession,
                api: api,
                capabilityEnabled: true,
                dismissed: dismissed,
                onDismiss: () => setState(() => dismissed = true),
                onRefresh: () => refreshed++,
                onFillComposer: filled.add,
              ),
            ],
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('此 Worktree 包含未授权的初始化命令（tap-code.json）'), findsOneWidget);
    await tester.tap(find.text('查看并允许'));
    await tester.pumpAndSettle();

    expect(find.text('npm run codegen'), findsAtLeastNWidgets(1));
    expect(find.text('允许并在此 Worktree 执行'), findsOneWidget);
    await tester.tap(named('允许并在此 Worktree 执行'));
    await tester.pumpAndSettle();

    expect(trustBody, {'commandsHash': 'hash-abc', 'sessionId': 's1'});
    expect(refreshed, 1);

    // 切換為初始化失敗態，驗證錯誤展示與「交给它修」填入回呼。
    final failedSession = pagesSession('s2', {
      'worktree': {
        'name': 'issue-43',
        'branch': 'tap/wt-issue-43',
        'path': '/tmp/wt-issue-43',
        'base': 'main',
        'setupState': 'failed',
        'setupError': 'missing prisma binary',
      },
    });
    await tester.pumpWidget(
      pagesApp(
        Column(
          children: [
            WorktreeSetupNote(
              session: failedSession,
              api: api,
              capabilityEnabled: true,
              dismissed: false,
              onDismiss: () {},
              onFillComposer: filled.add,
            ),
          ],
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('missing prisma binary'), findsOneWidget);
    await tester.tap(find.text('交给它修'));
    await tester.pump();
    expect(filled.single, contains('missing prisma binary'));
  });

  testWidgets('ActionsSheet 在啟用 worktreeSetup 時提供「Worktree 环境准备…」入口並顯示摘要', (tester) async {
    final api = PagesApi({
      'GET /sessions/s1/settings/actions': (uri, body) => {
        'path': '/tmp/p/tap-code.json',
        'content':
            '{"actions":[{"name":"测试","command":"npm test"}],"worktree":{"link":["node_modules"],"copy":[".env"]}}',
        'etag': 'e1',
        'exists': true,
        'format': 'json',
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
    });

    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        Opener(
          open: (context) => showActionsSheet(context, api: api, sessionId: 's1', projectId: 'p1', worktreeSetup: true),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Worktree 环境准备…'), findsOneWidget);
    expect(find.text('共享 1 · 复制 1'), findsOneWidget);
    await tester.tap(named('Worktree 环境准备…'));
    await tester.pumpAndSettle();
    expect(find.text('共享目录（软链接）'), findsOneWidget);
  });
}
