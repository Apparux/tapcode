// PR 智能預填與目標分支切換、未推送提交一鍵推送、草稿／編輯／0.6 秒確認合併與關閉、CI 失敗日誌預覽與「交给它修」測試。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/git.dart'
    show Check, GitStatus, PullInfo, applyAutoFilledSnippet, canReadActionsCheckLog, formatCheckFixPrompt;
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/branch_menu.dart';
import 'package:tap_code/pages/session/git_menus.dart';
import 'package:tap_code/pages/session/inspector.dart';
import 'package:tap_code/pages/session/pull_request.dart' show PullCard, PullStrip, clearPullDrafts;
import 'package:tap_code/pages/session/result_panel.dart' show ResultActions;
import 'package:tap_code/state/git_feed.dart';
import 'package:tap_code/state/git_runner.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/drop_menu.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart' show named;
import 'test_now.dart';

class _PrApi extends Api {
  _PrApi() : super('http://fake');

  final requests = <(String, String, Object?)>[];
  Map<String, Object?> pullResponse = {
    'available': true,
    'branch': 'tap/wt-issue-42',
    'base': 'main',
    'defaultBase': 'main',
    'ahead': 1,
    'behind': 0,
    'pr': null,
    'checks': <Object>[],
  };

  Map<String, Object?> gitStatus({int ahead = 1}) => {
    'repo': true,
    'branch': 'tap/wt-issue-42',
    'upstream': 'origin/tap/wt-issue-42',
    'ahead': ahead,
    'behind': 0,
    'head': 'a09cf76aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    'files': [
      {'path': 'src/login.ts', 'kind': 'modified', 'added': 2, 'removed': 1},
    ],
  };

  Object? _reply(String method, String path, [Object? body]) {
    final uri = Uri.parse(path);
    requests.add((method, path, body));
    if (method == 'GET' && uri.path == '/sessions/s1/git/status') {
      return gitStatus();
    }
    if (method == 'GET' && uri.path == '/sessions/s1/git/log') {
      return {'commits': <Object>[], 'more': false};
    }
    if (method == 'GET' && uri.path == '/sessions/s1/git/pr') {
      return pullResponse;
    }
    if (method == 'GET' && uri.path == '/sessions/s1/git/pr/prefill') {
      final base = uri.queryParameters['base'] ?? 'main';
      return {
        'branch': 'tap/wt-issue-42',
        'base': base,
        'bases': ['main', 'develop'],
        'commitCount': base == 'develop' ? 1 : 2,
        'title': base == 'develop' ? 'fix: login timeout (develop)' : 'fix: login timeout',
        'body': base == 'develop' ? '- target develop branch' : '- fix session expiry\n- add retry test',
      };
    }
    if (method == 'POST' && uri.path == '/sessions/s1/git/pr') {
      final req = (body! as Map).cast<String, dynamic>();
      pullResponse = {
        ...pullResponse,
        'pr': {
          'number': 42,
          'title': req['title'],
          'body': req['body'] ?? '',
          'url': 'https://github.com/acme/demo/pull/42',
          'state': 'open',
          'draft': req['draft'] == true,
          'baseRef': req['base'] ?? 'main',
          'headRef': 'tap/wt-issue-42',
          'checks': <Object>[],
        },
      };
      return {'status': gitStatus(ahead: 0), 'message': '已建立 PR #42'};
    }
    if (method == 'PATCH' && uri.path == '/sessions/s1/git/pr') {
      final req = (body! as Map).cast<String, dynamic>();
      final oldPr = (pullResponse['pr']! as Map).cast<String, dynamic>();
      final updated = {
        ...oldPr,
        if (req['title'] != null) 'title': req['title'],
        if (req['body'] != null) 'body': req['body'],
        if (req['draft'] != null) 'draft': req['draft'],
      };
      pullResponse = {...pullResponse, 'pr': updated};
      return {'pr': updated, 'message': '已更新 PR'};
    }
    if (method == 'POST' && uri.path == '/sessions/s1/git/push') {
      pullResponse = {...pullResponse, 'ahead': 0};
      return {'status': gitStatus(ahead: 0), 'message': '已推送到远程分支'};
    }
    if (method == 'POST' && uri.path == '/sessions/s1/git/pr/merge') {
      final oldPr = (pullResponse['pr']! as Map).cast<String, dynamic>();
      pullResponse = {
        ...pullResponse,
        'pr': {...oldPr, 'state': 'merged'},
      };
      return {'status': gitStatus(ahead: 0), 'message': '已合并 PR #42'};
    }
    if (method == 'POST' && uri.path == '/sessions/s1/git/pr/state') {
      final req = (body! as Map).cast<String, dynamic>();
      final oldPr = (pullResponse['pr']! as Map).cast<String, dynamic>();
      pullResponse = {
        ...pullResponse,
        'pr': {...oldPr, 'state': req['action'] == 'close' ? 'closed' : 'open'},
      };
      return {'message': '已更新 PR 状态'};
    }
    if (method == 'GET' && uri.path == '/sessions/s1/git/pr/checks/log') {
      return {
        'name': uri.queryParameters['name'] ?? 'unit-test',
        'runId': 9001,
        'jobId': 9002,
        'log': 'FAIL test/auth.spec.ts\nAssertionError: expected 200 to equal 401',
        'truncated': false,
      };
    }
    if (method == 'GET' && uri.path == '/sessions/s1/git/branches') {
      return {
        'current': 'tap/wt-issue-42',
        'local': [
          {
            'name': 'tap/wt-issue-42',
            'current': true,
            'hash': 'a09cf76aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            'upstream': 'origin/tap/wt-issue-42',
            'ahead': 0,
            'behind': 0,
            'gone': false,
            'at': 1000,
            'subject': 'fix login',
          },
        ],
        'remote': <Object>[],
        'remotes': ['origin'],
      };
    }
    return const {'ok': true};
  }

  Future<T> _call<T>(String method, String path, [Object? body]) async =>
      jsonDecode(jsonEncode(_reply(method, path, body))) as T;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) => _call<T>('POST', path, body);

  @override
  Future<T> patch<T>(String path, [Object? body]) => _call<T>('PATCH', path, body);

  @override
  Future<T> patchWithin<T>(String path, Object? body, Duration wait) => _call<T>('PATCH', path, body);
}

class _FakeLevels extends DropLevels {
  @override
  bool get open => true;
  @override
  void close() {}
  @override
  void confirm(DropConfirm confirm) {}
  @override
  void pop() {}
  @override
  void push(DropLevel level) {}
  @override
  void replace(DropLevel level) {}
}

class _PrSpace extends ServerSpace {
  _PrSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    capabilities = const {'prManage': true};
  }

  final _PrApi fake;

  @override
  Api get api => fake;
}

Widget _wrap(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
  builder: (context, inner) => TapThemeScope(brightness: Brightness.light, child: inner!),
  home: DefaultTextStyle.merge(
    style: const TextStyle(fontFamily: testSans, leadingDistribution: TextLeadingDistribution.even),
    child: child,
  ),
);

Session _makeSession() => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': 'PR 闭环测试',
  'agent': 'claude',
  'createdAt': testNow - 20000,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

void main() {
  setUp(clearPullDrafts);
  tearDown(clearPullDrafts);

  test('CI 日誌連結識別、修復提示詞拼裝與草稿自動替換／換行附加邏輯', () {
    const ghFail = Check(
      name: 'unit-test',
      state: 'fail',
      url: 'https://github.com/acme/demo/actions/runs/12345/job/67890',
    );
    const ghPass = Check(name: 'lint', state: 'pass', url: 'https://github.com/acme/demo/actions/runs/12345/job/11111');
    const externalFail = Check(name: 'vercel', state: 'fail', url: 'https://vercel.com/acme/demo/123');
    expect(canReadActionsCheckLog(ghFail), isTrue);
    expect(canReadActionsCheckLog(ghPass), isFalse);
    expect(canReadActionsCheckLog(externalFail), isFalse);

    final prompt = formatCheckFixPrompt('unit-test', 'Error: boom');
    expect(prompt, contains('CI 检查「unit-test」未通过'));
    expect(prompt, contains('```text\nError: boom\n```'));

    final first = applyAutoFilledSnippet('', prompt);
    expect(first, prompt);
    // 前一段自動填入未改動時，再次點擊另一個失敗檢查直接替換而非堆疊兩份。
    final secondPrompt = formatCheckFixPrompt('e2e-test', 'Timeout 5000ms');
    expect(applyAutoFilledSnippet(first, secondPrompt, previousSnippet: prompt), secondPrompt);
    // 使用者已有手寫草稿時，換行附加在後面。
    expect(applyAutoFilledSnippet('先看 auth 模块', secondPrompt, previousSnippet: prompt), '先看 auth 模块\n$secondPrompt');
  });

  testWidgets('智能建立 PR：自動讀取 prefill、切換目標分支重抓預填並送出 base', (tester) async {
    await phone(tester);
    final api = _PrApi();
    final space = _PrSpace(api);
    final git = GitFeed(space, 's1')..settle(api.gitStatus());
    final view = ValueNotifier(defaultView.patch(tab: InspectorTab.git));

    await tester.pumpWidget(
      _wrap(
        Inspector(
          data: InspectorData(
            space: space,
            session: _makeSession(),
            onMissing: (_) {},
            feed: Fixed([UserEvent(uuid: 'u1', at: 1000, text: '建 PR')]),
            available: true,
            git: git,
            prefs: Prefs.memory(),
          ),
          view: view,
          sheet: true,
          onClose: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    await tester.tap(find.text('建立 PR…'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    expect(find.text('fix: login timeout'), findsOneWidget);
    expect(find.textContaining('fix session expiry'), findsOneWidget);

    // 切換目標分支 main -> develop，未手改的標題與說明自動跟隨更新。
    await tester.tap(named('PR 目标分支'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('develop').last);
    await tester.pumpAndSettle();

    expect(find.text('fix: login timeout (develop)'), findsOneWidget);

    await tester.tap(find.text('建立 PR'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    final createCall = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/sessions/s1/git/pr').single;
    expect(createCall.$3, {
      'title': 'fix: login timeout (develop)',
      'body': '- target develop branch',
      'draft': false,
      'base': 'develop',
    });

    await tester.pumpWidget(const SizedBox());
    git.dispose();
  });

  testWidgets('既有 PR 管理：未推送橫幅一鍵推送、草稿轉正式、CI 失敗查看日誌與「交给它修」（不自動發送）、0.6 秒防誤觸合併', (tester) async {
    await phone(tester);
    final api = _PrApi()
      ..pullResponse = {
        'available': true,
        'branch': 'tap/wt-issue-42',
        'base': 'main',
        'defaultBase': 'main',
        'ahead': 2,
        'behind': 0,
        'pr': {
          'number': 42,
          'title': 'fix: login timeout',
          'body': 'Initial body',
          'url': 'https://github.com/acme/demo/pull/42',
          'state': 'open',
          'draft': true,
          'mergeState': 'DIRTY',
          'checks': [
            {'name': 'unit-test', 'state': 'fail', 'url': 'https://github.com/acme/demo/actions/runs/9001/job/9002'},
          ],
        },
        'checks': <Object>[],
      };
    final space = _PrSpace(api);
    final git = GitFeed(space, 's1')..settle(api.gitStatus(ahead: 2));
    final view = ValueNotifier(defaultView.patch(tab: InspectorTab.git));
    final composerFills = <String>[];

    await tester.pumpWidget(
      _wrap(
        Inspector(
          data: InspectorData(
            space: space,
            session: _makeSession(),
            onMissing: (_) {},
            feed: Fixed([UserEvent(uuid: 'u1', at: 1000, text: '修 CI')]),
            available: true,
            git: git,
            prefs: Prefs.memory(),
            onFillComposer: composerFills.add,
          ),
          view: view,
          sheet: true,
          onClose: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    // 合併衝突標籤與未推送提交橫幅。
    expect(find.text('存在合并冲突'), findsOneWidget);
    expect(find.text('本地有 2 个提交尚未推送至 PR'), findsOneWidget);
    await tester.tap(find.text('推送更新'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/sessions/s1/git/push'), isTrue);

    // 失敗檢查：「查看日志」展開內聯日誌框，「交给它修」填入輸入框回呼且不發送任何訊息接口。
    expect(find.text('查看日志'), findsOneWidget);
    await tester.tap(find.text('查看日志'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(find.textContaining('AssertionError: expected 200 to equal 401'), findsOneWidget);

    await tester.tap(find.text('交给它修'));
    await tester.pump(const Duration(milliseconds: 80));
    expect(composerFills, hasLength(1));
    expect(composerFills.single, contains('CI 检查「unit-test」未通过'));
    expect(composerFills.single, contains('AssertionError: expected 200 to equal 401'));
    expect(api.requests.any((r) => r.$2.contains('/queue') || r.$2.contains('/send')), isFalse);

    // 草稿轉為正式 PR。
    await tester.tap(find.text('转为正式 PR'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    final readyPatch = api.requests.where((r) => r.$1 == 'PATCH' && r.$2 == '/sessions/s1/git/pr').single;
    expect(readyPatch.$3, {'draft': false, 'number': 42});

    // 轉為正式 PR 後出現「合并 PR…」，展開後需過 0.6 秒冷卻才能確認合併。
    await tester.tap(find.text('合并 PR…'));
    await tester.pump();
    expect(find.text('压缩合并 Squash'), findsOneWidget);
    expect(find.text('合并后删除远程分支'), findsOneWidget);

    // 200ms 內點擊確認合併不會送出請求。
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('确认合并 PR'));
    await tester.pump();
    expect(api.requests.where((r) => r.$2 == '/sessions/s1/git/pr/merge'), isEmpty);

    // 滿 600ms 後點擊確認合併，送出 squash 合併請求；合併後仍保留歷史卡並提供「建立新 PR…」。
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('确认合并 PR'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    final mergeCall = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/sessions/s1/git/pr/merge').single;
    expect(mergeCall.$3, {'method': 'squash', 'deleteBranch': false, 'number': 42});
    expect(find.text('已合并'), findsOneWidget);
    expect(find.text('建立新 PR…'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    git.dispose();
  });

  testWidgets('改动分頁底部 PR 快捷條與 BranchMenu「Pull Request…」入口一鍵直達 Git 分頁', (tester) async {
    await phone(tester);
    final api = _PrApi();
    final space = _PrSpace(api);
    final git = GitFeed(space, 's1')..settle(api.gitStatus());
    final view = ValueNotifier(defaultView.patch(tab: InspectorTab.changes));

    await tester.pumpWidget(
      _wrap(
        Inspector(
          data: InspectorData(
            space: space,
            session: _makeSession(),
            onMissing: (_) {},
            feed: Fixed([UserEvent(uuid: 'u1', at: 1000, text: '查看改动')]),
            available: true,
            git: git,
            prefs: Prefs.memory(),
          ),
          view: view,
          sheet: true,
          onClose: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    // 功能分支尚無 PR 時，「改动」底部顯示「当前分支尚未建立 PR」與「建立 PR…」，點擊直達 Git 分頁並自動展開表單。
    expect(find.text('当前分支尚未建立 PR'), findsOneWidget);
    await tester.tap(find.text('建立 PR…'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(view.value.tab, InspectorTab.git);
    expect(find.text('fix: login timeout'), findsOneWidget);

    // 驗證底部狀態列 BranchMenu 的「Pull Request…」快捷入口。
    var openedPrFromBranch = 0;
    late BuildContext hostContext;
    final runner = GitRunner(space, 's1', git);
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) {
            hostContext = context;
            return BranchMenu(
              status: GitStatus.fromJson(api.gitStatus()),
              levels: _FakeLevels(),
              sheet: false,
              menus: GitMenus(
                space: space,
                session: 's1',
                runner: runner,
                working: false,
                agent: 'claude',
                onChanges: ({compose = false}) {},
                onCommit: (_) {},
                onOpenPullRequest: () => openedPrFromBranch++,
                prefs: Prefs.memory(),
                context: () => hostContext,
                look: GitItemLook.menu,
              ),
            );
          },
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Pull Request…'), findsOneWidget);
    await tester.tap(find.text('Pull Request…'));
    await tester.pump();
    expect(openedPrFromBranch, 1);

    await tester.pumpWidget(const SizedBox());
    runner.dispose();
    git.dispose();
  });

  testWidgets('PullCard 乐观状态更新与远端状态同步：操作刚完成时不因旧快照跳回，后续检查、审查与合并状态更新立即显示', (tester) async {
    await phone(tester);
    final api = _PrApi();

    // 模擬真實後端 PullActionReply：回傳含 info.pr 的完整物件以觸發 _optimistic。
    PullInfo makeInfo({
      required bool draft,
      String? review = 'review_required',
      String? mergeState = 'DIRTY',
      String checkState = 'pending',
    }) => PullInfo.fromJson({
      'available': true,
      'branch': 'tap/wt-issue-42',
      'base': 'main',
      'defaultBase': 'main',
      'ahead': 0,
      'behind': 0,
      'pr': {
        'number': 42,
        'title': 'fix: login timeout',
        'body': 'Initial body',
        'url': 'https://github.com/acme/demo/pull/42',
        'state': 'open',
        'draft': draft,
        'review': review,
        'baseRef': 'main',
        'headRef': 'tap/wt-issue-42',
        'mergeState': mergeState,
        'checks': [
          {'name': 'unit-test', 'state': checkState},
        ],
      },
    });

    final currentInfo = ValueNotifier<PullInfo>(makeInfo(draft: true));
    addTearDown(currentInfo.dispose);

    api.pullResponse = {
      'available': true,
      'branch': 'tap/wt-issue-42',
      'base': 'main',
      'defaultBase': 'main',
      'ahead': 0,
      'behind': 0,
      'pr': {
        'number': 42,
        'title': 'fix: login timeout',
        'body': 'Initial body',
        'url': 'https://github.com/acme/demo/pull/42',
        'state': 'open',
        'draft': true,
        'review': 'review_required',
        'baseRef': 'main',
        'headRef': 'tap/wt-issue-42',
        'mergeState': 'DIRTY',
        'checks': [
          {'name': 'unit-test', 'state': 'pending'},
        ],
      },
    };

    // PATCH 回傳含 info.pr 的真實後端結構（設定 _optimistic 為 draft: false）。
    final patchSpace = _PrSpace(_RealReplyPrApi(api));

    await tester.pumpWidget(
      _wrap(
        Scaffold(
          body: ValueListenableBuilder<PullInfo>(
            valueListenable: currentInfo,
            builder: (context, info, _) =>
                PullCard(pull: info.pr!, info: info, space: patchSpace, session: 's1', onLink: (_) {}),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('草稿'), findsOneWidget);
    expect(find.text('等审查'), findsOneWidget);
    expect(find.text('存在合并冲突'), findsOneWidget);
    expect(find.text('CI 1 进行中'), findsOneWidget);

    // 點擊「转为正式 PR」：設定 _optimistic（draft: false）。
    await tester.tap(find.text('转为正式 PR'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();
    expect(find.text('草稿'), findsNothing);
    expect(find.text('合并 PR…'), findsOneWidget);

    // 1. 操作剛完成時若有一筆在途的舊輪詢快照（仍為 draft: true，但檢查秒數微動）晚到，不得蓋掉新狀態而閃回「草稿」。
    currentInfo.value = PullInfo.fromJson({
      'available': true,
      'branch': 'tap/wt-issue-42',
      'base': 'main',
      'pr': {
        'number': 42,
        'title': 'fix: login timeout',
        'body': 'Initial body',
        'url': 'https://github.com/acme/demo/pull/42',
        'state': 'open',
        'draft': true,
        'review': 'review_required',
        'baseRef': 'main',
        'headRef': 'tap/wt-issue-42',
        'mergeState': 'DIRTY',
        'checks': [
          {'name': 'unit-test', 'state': 'pending', 'updatedAt': '2000-01-01T00:00:02Z'},
        ],
      },
    });
    await tester.pump();
    expect(find.text('草稿'), findsNothing);
    expect(find.text('合并 PR…'), findsOneWidget);

    // 2. 後端重讀追上 draft: false 後，後續 CI 通過、審查變為 approved、合併衝突解除（number/state/draft/title/body 均未變），必須清除 _optimistic 並顯示最新狀態。
    currentInfo.value = makeInfo(draft: false, review: 'review_required', mergeState: 'DIRTY', checkState: 'pending');
    await tester.pump();
    currentInfo.value = makeInfo(draft: false, review: 'approved', mergeState: 'CLEAN', checkState: 'pass');
    await tester.pump();

    expect(find.text('已批准'), findsOneWidget);
    expect(find.text('存在合并冲突'), findsNothing);
    expect(find.text('CI 1 通过'), findsOneWidget);
  });

  testWidgets('从「改动」点击「建立 PR…」：取消并切走切回不展开，再次点击及重建检视面板后点击均可正常展开，未传 onConsumeCreateToken 亦不重复展开', (tester) async {
    await phone(tester);
    final api = _PrApi();
    final space = _PrSpace(api);
    final git = GitFeed(space, 's1')..settle(api.gitStatus());
    final view = ValueNotifier(defaultView.patch(tab: InspectorTab.changes));

    await tester.pumpWidget(
      _wrap(
        Inspector(
          key: const ValueKey('inspector-1'),
          data: InspectorData(
            space: space,
            session: _makeSession(),
            onMissing: (_) {},
            feed: Fixed([UserEvent(uuid: 'u1', at: 1000, text: '查看改动')]),
            available: true,
            git: git,
            prefs: Prefs.memory(),
          ),
          view: view,
          sheet: true,
          onClose: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    // 1. 第一次從「改动」點擊「建立 PR…」展開表單。
    await tester.tap(find.text('建立 PR…'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(view.value.tab, InspectorTab.git);
    expect(find.text('建立 PR'), findsOneWidget);

    // 2. 取消收起建立表單。
    await tester.tap(find.text('取消'));
    await tester.pump();
    expect(find.text('建立 PR'), findsNothing);
    expect(find.text('建立 PR…'), findsOneWidget);

    // 3. 切回「改动」（卸載 GitPanel / PullStrip），再切回「Git」（重新掛載 PullStrip），不得自動展開建立表單。
    view.value = view.value.patch(tab: InspectorTab.changes);
    await tester.pump(const Duration(milliseconds: 80));
    view.value = view.value.patch(tab: InspectorTab.git);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(find.text('建立 PR'), findsNothing);
    expect(find.text('建立 PR…'), findsOneWidget);

    // 4. 第二次切回「改动」並再次點擊「建立 PR…」，必須再次自動展開建立表單。
    view.value = view.value.patch(tab: InspectorTab.changes);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    await tester.tap(find.text('建立 PR…'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(view.value.tab, InspectorTab.git);
    expect(find.text('建立 PR'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pump();
    expect(find.text('建立 PR'), findsNothing);

    // 5. 檢視面板重新建立（新的 ValueNotifier 從序號 0 開始）後點擊「建立 PR…」，同樣必須展開建立表單。
    final freshView = ValueNotifier(defaultView.patch(tab: InspectorTab.changes));
    addTearDown(freshView.dispose);
    await tester.pumpWidget(
      _wrap(
        Inspector(
          key: const ValueKey('inspector-2'),
          data: InspectorData(
            space: space,
            session: _makeSession(),
            onMissing: (_) {},
            feed: Fixed([UserEvent(uuid: 'u1', at: 1000, text: '查看改动')]),
            available: true,
            git: git,
            prefs: Prefs.memory(),
          ),
          view: freshView,
          sheet: true,
          onClose: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    await tester.tap(find.text('建立 PR…'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(freshView.value.tab, InspectorTab.git);
    expect(find.text('建立 PR'), findsOneWidget);

    // 6. 未傳 onConsumeCreateToken 的直接使用處：openCreateToken=1 展開一次，取消後父層重繪亦不會重複展開。
    final runner = GitRunner(space, 's1', git);
    final tick = ValueNotifier(0);
    addTearDown(tick.dispose);
    final standaloneInfo = PullInfo.fromJson(api.pullResponse);
    final standaloneStatus = GitStatus.fromJson(api.gitStatus());
    await tester.pumpWidget(
      _wrap(
        Scaffold(
          body: ValueListenableBuilder<int>(
            valueListenable: tick,
            builder: (context, _, _) => PullStrip(
              info: standaloneInfo,
              status: standaloneStatus,
              runner: runner,
              onReload: () {},
              onLink: (_) {},
              openCreateToken: 1,
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(find.text('建立 PR'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pump();
    expect(find.text('建立 PR'), findsNothing);

    tick.value++;
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(find.text('建立 PR'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    runner.dispose();
    git.dispose();
  });

  testWidgets('只读模式下「结果」分页的 PR 卡片隐藏合并、关闭、编辑与草稿切换操作', (tester) async {
    await phone(tester);
    final api = _PrApi()
      ..pullResponse = {
        'available': true,
        'branch': 'tap/wt-issue-42',
        'base': 'main',
        'defaultBase': 'main',
        'ahead': 0,
        'behind': 0,
        'pr': {
          'number': 42,
          'title': 'fix: login timeout',
          'body': 'Initial body',
          'url': 'https://github.com/acme/demo/pull/42',
          'state': 'open',
          'draft': false,
          'mergeState': 'CLEAN',
          'checks': [
            {'name': 'unit-test', 'state': 'fail', 'url': 'https://github.com/acme/demo/actions/runs/9001/job/9002'},
          ],
        },
        'checks': <Object>[],
      };
    final space = _PrSpace(api);
    final git = GitFeed(space, 's1')..settle(api.gitStatus(ahead: 0));
    final view = ValueNotifier(defaultView.patch(tab: InspectorTab.result));

    await tester.pumpWidget(
      _wrap(
        Inspector(
          data: InspectorData(
            space: space,
            session: _makeSession(),
            onMissing: (_) {},
            feed: Fixed([
              UserEvent(uuid: 'u1', at: 1000, text: '完成登录修复'),
              AssistantEvent(uuid: 'a1', at: 2000, text: '已完成修复'),
              TurnEvent(at: 2100, ms: 1000),
            ]),
            available: true,
            git: git,
            prefs: Prefs.memory(),
            readOnly: true,
            onFillComposer: (_) {},
            result: const ResultActions(),
          ),
          view: view,
          sheet: true,
          onClose: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    expect(find.text('PR 与 CI'), findsOneWidget);
    expect(find.textContaining('#42'), findsOneWidget);
    expect(find.text('合并 PR…'), findsNothing);
    expect(find.text('关闭 PR…'), findsNothing);
    expect(find.text('编辑'), findsNothing);
    expect(find.text('转为草稿'), findsNothing);
    expect(find.text('交给它修'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    git.dispose();
  });
}

class _RealReplyPrApi extends _PrApi {
  _RealReplyPrApi(this._inner);

  final _PrApi _inner;

  @override
  Object? _reply(String method, String path, [Object? body]) {
    final res = _inner._reply(method, path, body);
    if (method == 'PATCH' && Uri.parse(path).path == '/sessions/s1/git/pr' && res is Map) {
      return {'status': _inner.gitStatus(ahead: 0), 'info': _inner.pullResponse, 'message': res['message'] ?? '已更新 PR'};
    }
    return res;
  }
}
