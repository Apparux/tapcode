// Git 標籤管理介面測試：
// 1. 舊版後端（404 或能力關閉）靜默隱藏「标签」入口與推送勾選。
// 2. 先立即顯示本地標籤，遠端回應後標示「未推送」「仅在远程」「与远程不一致」，已同步不加標示；遠端失敗顯示原因與「重试」且本地清單照常可用。
// 3. 搜尋與數千個標籤透過 ListView.builder 流暢渲染與捲動。
// 4. 單一標籤操作：推送、簽出（含游離 HEAD 確認與未提交改動自動貯藏）、複製名稱、在提交記錄中查看、分開的本機／遠端刪除確認。
// 5. 「新建标签」記住「同时推送到 <远程>」（無遠端時隱藏），本地建立成功但推送失敗時明確告知已建立並提供「再次推送」。
// 6. 唯讀模式可查看與複製，寫入操作停用。
import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/git.dart';
import 'package:tap_code/pages/session/branch_menu.dart';
import 'package:tap_code/pages/session/git_menus.dart';
import 'package:tap_code/state/git_runner.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/drop_menu.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'pages_fakes.dart' show PagesApi, PagesSpace;

class _AsyncPagesApi extends PagesApi {
  _AsyncPagesApi(super.routes, {this.asyncRoutes = const {}});

  final Map<String, Future<Object?> Function(Uri uri, Object? body)> asyncRoutes;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _callAsync<T>('GET', path, null);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) =>
      _callAsync<T>('POST', path, body ?? const {});

  Future<T> _callAsync<T>(String method, String path, Object? body) async {
    final uri = Uri.parse(path);
    final key = '$method ${uri.path}';
    final handler = asyncRoutes[key];
    if (handler != null) {
      requests.add((method, path, body));
      final answer = await handler(uri, body);
      if (answer is ApiError) throw answer;
      return jsonDecode(jsonEncode(answer)) as T;
    }
    return method == 'GET' ? super.get<T>(path, wait: Api.timeout) : super.post<T>(path, body, Api.timeout);
  }
}

class _TestSpace extends PagesSpace {
  _TestSpace(super.fake, {Map<String, dynamic> capabilities = const {}}) {
    this.capabilities = capabilities;
  }
}

const _defaultStatus = GitStatus(
  repo: true,
  branch: 'main',
  upstream: 'origin/main',
  head: '1111111222222233333334444444555555566666',
);

const _baseBranches = {
  'local': [
    {'name': 'main', 'current': true, 'upstream': 'origin/main', 'at': 1700000000, 'subject': '初始提交'},
  ],
  'remote': [
    {'name': 'origin/main', 'branch': 'main', 'at': 1700000000, 'subject': '初始提交'},
  ],
};

Future<void> _pumpBranchHost(
  WidgetTester tester, {
  required _TestSpace space,
  required GitRunner runner,
  bool sheet = true,
  bool readOnly = false,
  Prefs? prefs,
  ValueChanged<String>? onCommit,
  void Function({bool compose})? onChanges,
  Size size = const Size(390, 844),
  Brightness brightness = Brightness.light,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MediaQuery(
      key: UniqueKey(),
      data: MediaQueryData(size: size, platformBrightness: brightness),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: TapThemeScope(
          brightness: brightness,
          child: UiScale(
            touch: sheet,
            child: Overlay(
              initialEntries: [
                OverlayEntry(
                  builder: (context) {
                    GitMenus buildMenus(GitItemLook look) => GitMenus(
                      space: space,
                      session: 's1',
                      runner: runner,
                      working: false,
                      agent: 'claude',
                      onChanges: onChanges ?? ({bool compose = false}) {},
                      onCommit: onCommit,
                      prefs: prefs,
                      context: () => context,
                      look: look,
                    );
                    if (sheet) {
                      return Container(
                        color: TapTheme.colorsOf(context).bg,
                        child: LevelsPage(
                          title: '分支',
                          padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
                          onClose: () {},
                          builder: (context, levels) => BranchMenu(
                            menus: buildMenus(GitItemLook.sheet),
                            levels: levels,
                            status: _defaultStatus,
                            sheet: true,
                            readOnly: readOnly,
                          ),
                        ),
                      );
                    }
                    final handle = DropMenuHandle();
                    WidgetsBinding.instance.addPostFrameCallback((_) => handle.open());
                    return Align(
                      alignment: Alignment.topLeft,
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: DropMenu(
                          handle: handle,
                          back: '分支',
                          anchor: (open, toggle) => GestureDetector(onTap: toggle, child: const Text('打开分支')),
                          builder: (context, levels) => SizedBox(
                            width: 290,
                            child: BranchMenu(
                              menus: buildMenus(GitItemLook.menu),
                              levels: levels,
                              status: _defaultStatus,
                              sheet: false,
                              readOnly: readOnly,
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  testWidgets('舊版後端缺少標籤接口（404）時靜默隱藏「标签」入口且不報錯', (tester) async {
    final api = _AsyncPagesApi({
      'GET /sessions/s1/git/branches': (_, _) => _baseBranches,
      // 未登記 /sessions/s1/git/tags，PagesApi 會回 404。
    });
    final space = _TestSpace(api);
    final runner = GitRunner(space, 's1', null);
    addTearDown(runner.dispose);

    await _pumpBranchHost(tester, space: space, runner: runner, sheet: true);

    expect(find.text('标签'), findsNothing);
    expect(find.textContaining('无法读取'), findsNothing);
    expect(find.text('main'), findsOneWidget);
  });

  testWidgets('capabilities.gitTags 為 false 時不請求 /tags 並隱藏入口', (tester) async {
    final api = _AsyncPagesApi({'GET /sessions/s1/git/branches': (_, _) => _baseBranches});
    final space = _TestSpace(api, capabilities: const {'gitTags': false});
    final runner = GitRunner(space, 's1', null);
    addTearDown(runner.dispose);

    await _pumpBranchHost(tester, space: space, runner: runner, sheet: true);

    expect(find.text('标签'), findsNothing);
    expect(api.sent('GET', '/sessions/s1/git/tags'), isEmpty);
  });

  testWidgets('先立即顯示本地標籤，遠端回應後標示狀態，已同步不加標示；遠端失敗顯示原因與重试且本地照常可用', (tester) async {
    final remoteGate = Completer<Object?>();
    var remoteAttempt = 0;
    final api = _AsyncPagesApi(
      {
        'GET /sessions/s1/git/branches': (_, _) => _baseBranches,
        'GET /sessions/s1/git/tags': (_, _) => {
          'tags': [
            {
              'name': 'v1.3.0',
              'hash': '3333333aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
              'at': 1700000300,
              'annotated': true,
              'subject': '待发布版本',
            },
            {
              'name': 'v1.2.0',
              'hash': '2222222aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
              'at': 1700000200,
              'annotated': false,
              'subject': '不一致标签',
            },
            {
              'name': 'v1.1.0',
              'hash': '1111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
              'at': 1700000100,
              'annotated': true,
              'subject': '已同步版本',
            },
          ],
          'remotes': ['origin'],
          'defaultRemote': 'origin',
        },
      },
      asyncRoutes: {
        'GET /sessions/s1/git/tags/remote': (_, _) async {
          remoteAttempt++;
          if (remoteAttempt == 1) return remoteGate.future;
          return {
            'remote': 'origin',
            'tags': [
              {'name': 'v1.1.0', 'hash': '1111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'},
              {'name': 'v1.2.0', 'hash': '9999999bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'},
              {'name': 'v1.0.0', 'hash': '0000000ccccccccccccccccccccccccccccccccc'},
            ],
          };
        },
      },
    );
    final space = _TestSpace(api);
    final runner = GitRunner(space, 's1', null);
    addTearDown(runner.dispose);

    await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(1700000600 * 1000)), () async {
      await _pumpBranchHost(tester, space: space, runner: runner, sheet: true);

      // 進入「标签」下一層。
      expect(find.text('标签'), findsOneWidget);
      await tester.tap(find.text('标签'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 遠端尚未完成時，本地標籤已立即列出且不誤標「未推送」。
      expect(find.text('v1.3.0'), findsOneWidget);
      expect(find.text('v1.2.0'), findsOneWidget);
      expect(find.text('v1.1.0'), findsOneWidget);
      expect(find.text('正在获取远程 origin 的标签状态…'), findsOneWidget);
      expect(find.text('未推送'), findsNothing);

      // 第一次遠端讀取失敗：顯示原因與「重试」，本地清單仍照常顯示。
      remoteGate.complete(ApiError('无法连接远程仓库', 502, {'error': '无法连接远程仓库', 'kind': 'network'}));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.textContaining('无法获取远程 origin 的标签状态'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('v1.3.0'), findsOneWidget);

      // 點擊「重试」後遠端成功：標示「未推送」「与远程不一致」「仅在远程」，已同步 v1.1.0 不加標示。
      await tester.tap(find.text('重试'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('未推送'), findsOneWidget);
      expect(find.text('与远程不一致'), findsOneWidget);
      expect(find.text('仅在远程'), findsOneWidget);
      expect(find.text('v1.0.0'), findsOneWidget);
      expect(find.text('已同步'), findsNothing);
    });
  });

  testWidgets('桌面浮層可流暢承載 2000 個標籤並透過搜尋即時篩選', (tester) async {
    final manyTags = [
      for (var i = 2000; i >= 1; i--)
        {
          'name': 'v0.$i.0',
          'hash': '${i.toRadixString(16).padLeft(7, '0')}aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          'at': 1700000000 + i,
          'annotated': false,
          'subject': '提交 #$i',
        },
    ];
    final api = _AsyncPagesApi({
      'GET /sessions/s1/git/branches': (_, _) => _baseBranches,
      'GET /sessions/s1/git/tags': (_, _) => {'tags': manyTags, 'remotes': const []},
    });
    final space = _TestSpace(api);
    final runner = GitRunner(space, 's1', null);
    addTearDown(runner.dispose);

    await _pumpBranchHost(tester, space: space, runner: runner, sheet: false, size: const Size(1280, 860));

    await tester.tap(find.text('标签'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 只按需建構可見列（ListView.builder），不會一次建構 2000 列也不會溢出。
    expect(tester.takeException(), isNull);
    expect(find.text('v0.2000.0'), findsOneWidget);
    expect(find.text('v0.1.0'), findsNothing);

    // 搜尋定位到末端標籤。
    await tester.enterText(find.bySemanticsLabel('搜索标签'), 'v0.1.0');
    await tester.pump();
    expect(find.descendant(of: find.byType(ListView), matching: find.text('v0.1.0')), findsOneWidget);
    expect(find.text('提交 #1'), findsOneWidget);
    expect(find.text('v0.2000.0'), findsNothing);
  });

  testWidgets('標籤操作：推送、複製名稱、在提交記錄中查看、簽出（含髒工作區貯藏）與分開的本機／遠端刪除確認', (tester) async {
    String? copiedText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copiedText = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

    var detachCount = 0;
    final api = _AsyncPagesApi({
      'GET /sessions/s1/git/branches': (_, _) => _baseBranches,
      'GET /sessions/s1/git/tags': (_, _) => {
        'tags': [
          {
            'name': 'v2.0.0',
            'hash': 'aaaaaaa111111111111111111111111111111111',
            'at': 1700000300,
            'annotated': true,
            'subject': '待推送版',
          },
          {
            'name': 'v1.0.0',
            'hash': 'bbbbbbb222222222222222222222222222222222',
            'at': 1700000100,
            'annotated': true,
            'subject': '已发布版',
          },
        ],
        'remotes': ['origin'],
        'defaultRemote': 'origin',
      },
      'GET /sessions/s1/git/tags/remote': (_, _) => {
        'remote': 'origin',
        'tags': [
          {'name': 'v1.0.0', 'hash': 'bbbbbbb222222222222222222222222222222222'},
        ],
      },
      'POST /sessions/s1/git/tags/push': (_, _) => {'message': '已推送标签 v2.0.0 到 origin'},
      'POST /sessions/s1/git/tags/delete': (_, body) => {'message': '已删除标签 ${(body as Map)['name']}'},
      'POST /sessions/s1/git/detach': (_, body) {
        detachCount++;
        final map = body as Map;
        if (map['autostash'] != true) {
          return ApiError('工作区有未提交的改动', 409, {'error': '工作区有未提交的改动', 'kind': 'dirty'});
        }
        return {'message': '已签出到游离 HEAD'};
      },
    });
    final space = _TestSpace(api);
    final runner = GitRunner(space, 's1', null);
    addTearDown(runner.dispose);

    String? inspectedCommit;
    await _pumpBranchHost(
      tester,
      space: space,
      runner: runner,
      sheet: true,
      onCommit: (hash) => inspectedCommit = hash,
    );

    // 1. 推送未推送標籤 v2.0.0。
    await tester.tap(find.text('标签'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('v2.0.0'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('推送到 origin'), findsOneWidget);
    expect(find.text('删除本地标签…'), findsOneWidget);
    expect(find.text('删除远程标签…'), findsNothing);
    await tester.tap(find.text('推送到 origin'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.sent('POST', '/sessions/s1/git/tags/push').single.$3, {'name': 'v2.0.0', 'remote': 'origin'});

    // 2. 重開後查看已同步標籤 v1.0.0：複製名稱、查看提交、刪除遠端標籤確認。
    await _pumpBranchHost(
      tester,
      space: space,
      runner: runner,
      sheet: true,
      onCommit: (hash) => inspectedCommit = hash,
    );
    await tester.tap(find.text('标签'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('v1.0.0'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('删除本地标签…'), findsOneWidget);
    expect(find.text('删除远程标签…'), findsOneWidget);

    await tester.tap(find.text('复制名称'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(copiedText, 'v1.0.0');

    // 在提交記錄中查看。
    await _pumpBranchHost(
      tester,
      space: space,
      runner: runner,
      sheet: true,
      onCommit: (hash) => inspectedCommit = hash,
    );
    await tester.tap(find.text('标签'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('v1.0.0'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('在提交记录中查看'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(inspectedCommit, 'bbbbbbb222222222222222222222222222222222');

    // 刪除遠端標籤：二次確認必須明示遠端名稱與發布流程風險，並附帶 expectedHash。
    await _pumpBranchHost(tester, space: space, runner: runner, sheet: true);
    await tester.tap(find.text('标签'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('v1.0.0'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('删除远程标签…'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('origin'), findsWidgets);
    expect(find.textContaining('发布流程'), findsOneWidget);
    // 等待 DangerButton 的 0.6 秒防護解除後確認送出。
    await tester.pump(const Duration(milliseconds: 650));
    await tester.tap(find.text('删除远程标签'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.sent('POST', '/sessions/s1/git/tags/delete').last.$3, {
      'name': 'v1.0.0',
      'scope': 'remote',
      'remote': 'origin',
      'expectedHash': 'bbbbbbb222222222222222222222222222222222',
    });

    // 簽出標籤：先確認進入游離 HEAD，遇到 dirty 錯誤時提供「贮藏改动后继续」。
    await _pumpBranchHost(tester, space: space, runner: runner, sheet: true);
    await tester.tap(find.text('标签'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('v1.0.0'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('签出…'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('游离 HEAD'), findsOneWidget);
    await tester.tap(find.text('签出'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(detachCount, 1);
    expect(find.text('贮藏改动后继续'), findsOneWidget);
    await tester.tap(find.text('贮藏改动后继续'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(detachCount, 2);
    expect(api.sent('POST', '/sessions/s1/git/detach').last.$3, {
      'hash': 'bbbbbbb222222222222222222222222222222222',
      'autostash': true,
    });
  });

  testWidgets('新建標籤記住「同时推送到 <远程>」並在建立成功但推送失敗時提供「再次推送」', (tester) async {
    final prefs = Prefs.memory();

    final api = _AsyncPagesApi({
      'GET /sessions/s1/git/branches': (_, _) => _baseBranches,
      'GET /sessions/s1/git/tags': (_, _) => {
        'tags': const [],
        'remotes': ['origin'],
        'defaultRemote': 'origin',
      },
      'GET /sessions/s1/git/tags/remote': (_, _) => {'remote': 'origin', 'tags': const []},
      'POST /sessions/s1/git/tag': (_, _) => {
        'message': '已新建，推送失败：连不上远程仓库',
        'warning': {'error': '连不上远程仓库', 'kind': 'network'},
      },
      'POST /sessions/s1/git/tags/push': (_, _) => {'message': '已推送标签 v3.0.0 到 origin'},
    });
    final space = _TestSpace(api);
    final runner = GitRunner(space, 's1', null);
    addTearDown(runner.dispose);

    await _pumpBranchHost(tester, space: space, runner: runner, sheet: true, prefs: prefs);
    await tester.tap(find.text('标签'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('新建标签…'));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('同时推送到 origin'), findsOneWidget);
    await tester.enterText(find.bySemanticsLabel('标签名称'), 'v3.0.0');
    await tester.tap(find.text('同时推送到 origin'));
    await tester.pump();
    expect(prefs.gitTagPush, isTrue);

    await tester.tap(find.text('新建'));
    await tester.pump(const Duration(milliseconds: 50));

    // 送出的請求包含 push: true 與 remote: origin。
    expect(api.sent('POST', '/sessions/s1/git/tag').single.$3, {
      'name': 'v3.0.0',
      'hash': _defaultStatus.head,
      'message': '',
      'push': true,
      'remote': 'origin',
    });

    // 建立成功但推送失敗：停留在表單、明示已在本地建立並提供「再次推送」。
    expect(find.textContaining('标签 v3.0.0 已在本地创建'), findsOneWidget);
    expect(find.text('再次推送'), findsOneWidget);

    await tester.tap(find.text('再次推送'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.sent('POST', '/sessions/s1/git/tags/push').single.$3, {'name': 'v3.0.0', 'remote': 'origin'});
  });

  testWidgets('無遠端時新建標籤不顯示推送勾選；唯讀模式隱藏新建並停用寫入操作', (tester) async {
    final api = _AsyncPagesApi({
      'GET /sessions/s1/git/branches': (_, _) => _baseBranches,
      'GET /sessions/s1/git/tags': (_, _) => {
        'tags': [
          {'name': 'v0.1.0', 'hash': '1111111222222233333334444444555555566666', 'at': 1700000100, 'subject': '首版'},
        ],
        'remotes': const [],
      },
    });
    final space = _TestSpace(api);
    final runner = GitRunner(space, 's1', null);
    addTearDown(runner.dispose);

    // 正常模式無遠端：不顯示「同时推送到」。
    await _pumpBranchHost(tester, space: space, runner: runner, sheet: true);
    await tester.tap(find.text('标签'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('新建标签…'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('同时推送到'), findsNothing);

    // 唯讀模式：仍可開標籤清單並查看複製，但不顯示新建標籤、寫入操作標「仅可查看」。
    await _pumpBranchHost(tester, space: space, runner: runner, sheet: true, readOnly: true);
    await tester.tap(find.text('标签'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('新建标签…'), findsNothing);
    await tester.tap(find.text('v0.1.0'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('复制名称'), findsOneWidget);
    expect(find.text('仅可查看'), findsWidgets);
  });

  testWidgets('提交選單直接開啟新建標籤：新後端探測遠端並沿用上次選擇；舊後端靜默隱藏推送並可建立本地標籤', (tester) async {
    final prefs = Prefs.memory({'gitTagPush': true});

    // 新後端：直接呼叫 menus.tagForm(hash)，自動探測 /tags 並恢復勾選「同时推送到 origin」。
    final newApi = _AsyncPagesApi({
      'GET /sessions/s1/git/tags': (_, _) => {
        'tags': const [],
        'remotes': ['origin'],
        'defaultRemote': 'origin',
      },
      'POST /sessions/s1/git/tag': (_, _) => {'message': '已新建并推送标签 v4.0.0'},
    });
    final newSpace = _TestSpace(newApi);
    final newRunner = GitRunner(newSpace, 's1', null);
    addTearDown(newRunner.dispose);

    Future<void> pumpDirectTagForm(_TestSpace space, GitRunner runner) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MediaQuery(
          key: UniqueKey(),
          data: const MediaQueryData(size: Size(390, 844)),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: TapThemeScope(
              brightness: Brightness.light,
              child: UiScale(
                touch: true,
                child: Overlay(
                  initialEntries: [
                    OverlayEntry(
                      builder: (context) {
                        final menus = GitMenus(
                          space: space,
                          session: 's1',
                          runner: runner,
                          working: false,
                          agent: 'claude',
                          onChanges: ({bool compose = false}) {},
                          prefs: prefs,
                          context: () => context,
                        );
                        return Container(
                          color: TapTheme.colorsOf(context).bg,
                          child: LevelsPage(
                            title: '新建标签',
                            padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
                            onClose: () {},
                            builder: (context, levels) => menus.tagForm(_defaultStatus.head!).builder(context, levels),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    await pumpDirectTagForm(newSpace, newRunner);
    expect(find.text('同时推送到 origin'), findsOneWidget);
    await tester.enterText(find.bySemanticsLabel('标签名称'), 'v4.0.0');
    await tester.pump();
    await tester.tap(find.text('新建'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(newApi.sent('POST', '/sessions/s1/git/tag').single.$3, {
      'name': 'v4.0.0',
      'hash': _defaultStatus.head,
      'message': '',
      'push': true,
      'remote': 'origin',
    });

    // 舊後端（/tags 404）：不顯示推送選項、不報錯，送出時不帶 push／remote 欄位。
    final oldApi = _AsyncPagesApi({
      'POST /sessions/s1/git/tag': (_, _) => {'message': '已新建标签 v4.0.1'},
    });
    final oldSpace = _TestSpace(oldApi);
    final oldRunner = GitRunner(oldSpace, 's1', null);
    addTearDown(oldRunner.dispose);

    await pumpDirectTagForm(oldSpace, oldRunner);
    expect(find.textContaining('同时推送到'), findsNothing);
    await tester.enterText(find.bySemanticsLabel('标签名称'), 'v4.0.1');
    await tester.pump();
    await tester.tap(find.text('新建'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(oldApi.sent('POST', '/sessions/s1/git/tag').single.$3, {
      'name': 'v4.0.1',
      'hash': _defaultStatus.head,
      'message': '',
    });
  });

  testWidgets('刪除本地標籤送出 scope=local 與 expectedHash', (tester) async {
    final api = _AsyncPagesApi({
      'GET /sessions/s1/git/branches': (_, _) => _baseBranches,
      'GET /sessions/s1/git/tags': (_, _) => {
        'tags': [
          {'name': 'v1.5.0', 'hash': 'ccccccc333333333333333333333333333333333', 'at': 1700000100, 'subject': '本地标签'},
        ],
        'remotes': ['origin'],
        'defaultRemote': 'origin',
      },
      'GET /sessions/s1/git/tags/remote': (_, _) => {'remote': 'origin', 'tags': const []},
      'POST /sessions/s1/git/tags/delete': (_, _) => {'message': '已删除本地标签 v1.5.0'},
    });
    final space = _TestSpace(api);
    final runner = GitRunner(space, 's1', null);
    addTearDown(runner.dispose);

    await _pumpBranchHost(tester, space: space, runner: runner, sheet: true);
    await tester.tap(find.text('标签'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('v1.5.0'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('删除本地标签…'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('不影响远程仓库'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 650));
    await tester.tap(find.text('删除本地标签'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.sent('POST', '/sessions/s1/git/tags/delete').single.$3, {
      'name': 'v1.5.0',
      'scope': 'local',
      'expectedHash': 'ccccccc333333333333333333333333333333333',
    });
  });

  testWidgets('仅在远程的標籤：停用「签出…」與「在提交记录中查看」並提示「请先获取」，仍可複製與刪除遠端標籤', (tester) async {
    final api = _AsyncPagesApi({
      'GET /sessions/s1/git/branches': (_, _) => _baseBranches,
      'GET /sessions/s1/git/tags': (_, _) => {
        'tags': const [],
        'remotes': ['origin'],
        'defaultRemote': 'origin',
      },
      'GET /sessions/s1/git/tags/remote': (_, _) => {
        'remote': 'origin',
        'tags': [
          {'name': 'v0.9.0', 'hash': 'ddddddd444444444444444444444444444444444'},
        ],
      },
    });
    final space = _TestSpace(api);
    final runner = GitRunner(space, 's1', null);
    addTearDown(runner.dispose);

    String? inspectedCommit;
    await _pumpBranchHost(
      tester,
      space: space,
      runner: runner,
      sheet: true,
      onCommit: (hash) => inspectedCommit = hash,
    );
    await tester.tap(find.text('标签'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    await tester.tap(find.text('v0.9.0'));
    await tester.pump(const Duration(milliseconds: 50));

    // 狀態標示的寬度貼合文字，不撐滿整行。
    final badge = find.ancestor(of: find.text('仅在远程'), matching: find.byType(Container)).first;
    expect(tester.getSize(badge).width, lessThan(120));

    final checkoutItem = tester.widget<GitMenuItem>(find.widgetWithText(GitMenuItem, '签出…'));
    expect(checkoutItem.disabled, isTrue);
    expect(checkoutItem.hint, '请先获取');

    final inspectItem = tester.widget<GitMenuItem>(find.widgetWithText(GitMenuItem, '在提交记录中查看'));
    expect(inspectItem.disabled, isTrue);
    expect(inspectItem.hint, '请先获取');

    // 點擊停用項不應觸發簽出或查看提交。
    await tester.tap(find.text('在提交记录中查看'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(inspectedCommit, isNull);
    expect(api.sent('POST', '/sessions/s1/git/detach'), isEmpty);

    // 複製名稱與刪除遠端標籤仍可用，且不顯示本機刪除與推送。
    expect(find.text('复制名称'), findsOneWidget);
    expect(find.text('删除远程标签…'), findsOneWidget);
    expect(find.text('删除本地标签…'), findsNothing);
    expect(find.textContaining('推送'), findsNothing);
  });
}
