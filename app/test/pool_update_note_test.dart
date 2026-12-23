// 會話裡的「「A 名称」上的共享文件夹有新版本」提示，經真的會話畫面接線：
// - 工作目錄是副本的路徑或在它底下（先正規化）、新後端、來源有新版本時，輸入卡上方提示；「更新」打 update，成功用提醒寫
//   改了幾個檔；沒成功時就地寫說明與「在「Git」中处理」（diverged 寫要先在會話中合併，不給「推送本地改动」），「×」先收起結果、
//   再忽略這個版本。
// - 本地與來源各有新的提交（已分叉）：提示寫要先合併，不給「更新」。
// - 工作目錄不在副本裡、經中轉看的別台會話、舊後端沒有 `local` 與 `sourceChanged` 時不顯示，也不打 update。
// - 右側欄「Git」頂端有同一個提示（還沒讀到 git 狀態時也有）；已經在「Git」裡時，下一步改給「查看同步详情」。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/logic/pool.dart';
import 'package:tap_code/pages/session/git_panel.dart' show GitPanel;
import 'package:tap_code/pages/session/pool_sync_panel.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show phone;
import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(this.fake, {super.relay}) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    capabilities = {'kernelPool': true};
  }

  final FakeApi fake;
  final _listeners = <void Function(Map<String, dynamic>)>[];

  @override
  Api get api => fake;

  @override
  void listen(void Function(Map<String, dynamic> message) listener) => _listeners.add(listener);

  @override
  void unlisten(void Function(Map<String, dynamic> message) listener) => _listeners.remove(listener);

  void emit(Map<String, dynamic> message) {
    for (final fn in [..._listeners]) {
      fn(message);
    }
  }
}

const _base = '/data/pool/replicas/r-1';
const _hint = '「dev-linux」上的共享文件夹有新版本';

/// 一筆副本；[fresh] 是 false 時當作舊後端（沒有 `local` 也沒有 `sourceChanged`）；[diverged] 時本地有一個未推送的提交。
Map<String, Object?> _replica({
  bool hasUpdate = true,
  bool fresh = true,
  bool diverged = false,
  String path = '$_base/',
}) => {
  'id': 'r-1',
  'serverId': 'srv-a',
  'folderId': 'f-1',
  'name': 'api-core',
  'path': path,
  'state': 'ready',
  'epoch': 1,
  'createdAt': 1,
  'clonedAt': 2,
  'serverName': 'dev-linux',
  'remoteHead': 'abc1234',
  'branch': 'main',
  'head': 'abc1234',
  'hasUpdate': hasUpdate,
  'needsConfirmation': false,
  if (fresh) ...{
    'local': {'dirty': 1, 'ahead': diverged ? 1 : 0, 'behind': hasUpdate ? 2 : 0, 'canFastForward': !diverged},
    'sourceChanged': false,
  },
};

/// 假後端：副本清單照 [replica] 給（可以跟著測試改），更新照 [update] 回。
FakeApi _fake({required Map<String, Object?> Function() replica, Object? Function()? update}) =>
    FakeApi()
      ..answer = (method, path) => switch ((method, Uri.parse(path).path)) {
        ('GET', '/pool/replicas') => {
          'replicas': [replica()],
          'servers': [
            {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
          ],
          'writable': true,
        },
        ('GET', '/pool/replicas/r-1/pushes') => {'pushes': <Object>[]},
        ('GET', '/pool/servers/srv-a/available') => {
          'shares': [
            {'id': 'f-1', 'name': 'api-core', 'state': 'active', 'epoch': 1},
          ],
        },
        ('POST', '/pool/replicas/r-1/update') => update?.call(),
        _ => null,
      };

/// 工作目錄是 [directory] 的會話（照 `sessionWorkPath`，自選的目錄優先）；[replicaId] 是開會話時記下的副本。
Session _session(String directory, {String? replicaId}) => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '在共享文件夹里改',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
  'directory': directory,
  'poolReplicaId': ?replicaId,
});

/// 會話頁每一次查副本清單時帶的參數。
List<Map<String, String>> _listQueries(FakeApi fake) => [
  for (final (method, path) in fake.requests)
    if (method == 'GET' && Uri.parse(path).path == '/pool/replicas') Uri.parse(path).queryParameters,
];

Widget _screen(Session session, ServerSpace space, {bool visible = false}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: true,
    child: TapThemeScope(brightness: Brightness.light, child: child!),
  ),
  home: SessionScreen(
    session: session,
    space: space,
    now: 10,
    waiting: 0,
    visible: visible,
    onMenu: () {},
    onMissing: (_) {},
    onOpenPoolReplica: (_) {},
  ),
);

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 收掉會話畫面，等它的計時器（重新連線、提醒）走完。
Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 11));
}

List<String> _posts(FakeApi fake) => [
  for (final (method, path) in fake.requests)
    if (method == 'POST') path,
];

ApiError _conflict(String code, String message) => ApiError(message, 409, {'code': code, 'error': message});

void main() {
  setUp(clearInspectorViews);

  testWidgets('工作目錄在副本底下、來源有新版本：輸入卡上方提示，「更新」成功用提醒寫改了幾個檔，提示收起', (tester) async {
    await phone(tester);
    var hasUpdate = true;
    final fake = _fake(
      replica: () => _replica(hasUpdate: hasUpdate),
      update: () {
        hasUpdate = false;
        return {'replica': _replica(hasUpdate: false), 'result': 'updated', 'files': 2};
      },
    );
    // 工作目錄寫法不同（重複的斜線、「.」）：正規化後在副本底下。
    await tester.pumpWidget(_screen(_session('/data//pool/replicas/r-1/./src'), _Space(fake)));
    await _settle(tester);
    // 只查這個會話的副本：帶上工作目錄，後端不必逐一讀每個副本的狀態。
    expect(_listQueries(fake), isNotEmpty);
    expect(_listQueries(fake), everyElement({'path': '/data//pool/replicas/r-1/./src'}));
    expect(find.textContaining(_hint), findsOneWidget);
    expect(find.textContaining('更新不会覆盖本地未提交的改动'), findsOneWidget);

    await tester.tap(find.text('更新'));
    await _settle(tester);
    expect(_posts(fake), ['/pool/replicas/r-1/update']);
    expect(find.text('已更新到最新，改动 2 个文件'), findsOneWidget);
    expect(find.textContaining(_hint), findsNothing);
    await _close(tester);
  });

  testWidgets('更新沒成功（diverged）：就地寫要先在會話中合併、給「在「Git」中处理」不給推送；× 先收起結果、再忽略這個版本', (tester) async {
    await phone(tester);
    var diverged = false;
    final fake = _fake(
      replica: () => _replica(diverged: diverged),
      update: () {
        // 更新時才發現分叉：重讀的清單帶著本地的提交。
        diverged = true;
        return _conflict('diverged', '本地有 1 个尚未推送的提交，无法直接快进');
      },
    );
    await tester.pumpWidget(_screen(_session(_base), _Space(fake)));
    await _settle(tester);
    await tester.tap(find.text('更新'));
    await _settle(tester);
    expect(find.textContaining('无法更新到最新：$poolDivergedText'), findsOneWidget);
    expect(find.text('推送本地改动'), findsNothing);
    expect(find.text('在「Git」中处理'), findsOneWidget);

    // 「×」先收起結果：重讀後已分叉，一般的提示也改寫要先合併、不給「更新」。
    await tester.tap(find.bySemanticsLabel('关闭提示'));
    await _settle(tester);
    expect(find.textContaining('无法更新到最新'), findsNothing);
    expect(find.textContaining('$_hint。$poolDivergedText'), findsOneWidget);
    expect(find.text('更新'), findsNothing);
    expect(find.text('在「Git」中处理'), findsOneWidget);
    // 再按「×」忽略這個版本。
    await tester.tap(find.bySemanticsLabel('关闭提示'));
    await _settle(tester);
    expect(find.textContaining(_hint), findsNothing);
    expect(_posts(fake), ['/pool/replicas/r-1/update']);
    await _close(tester);
  });

  testWidgets('一開始就已分叉：提示寫要先在會話中合併，不給「更新」，也不打 update', (tester) async {
    await phone(tester);
    final fake = _fake(replica: () => _replica(diverged: true));
    await tester.pumpWidget(_screen(_session(_base), _Space(fake)));
    await _settle(tester);
    expect(find.textContaining('$_hint。$poolDivergedText'), findsOneWidget);
    expect(find.text('更新'), findsNothing);
    expect(find.text('在「Git」中处理'), findsOneWidget);
    expect(_posts(fake), isEmpty);
    await _close(tester);
  });

  testWidgets('記著副本的會話：查副本清單時帶上副本與工作目錄，提示照樣出現', (tester) async {
    await phone(tester);
    final fake = _fake(replica: _replica);
    await tester.pumpWidget(_screen(_session('$_base/src', replicaId: 'r-1'), _Space(fake)));
    await _settle(tester);
    expect(_listQueries(fake), isNotEmpty);
    expect(_listQueries(fake), everyElement({'id': 'r-1', 'path': '$_base/src'}));
    expect(find.textContaining(_hint), findsOneWidget);
    await _close(tester);
  });

  testWidgets('不顯示：工作目錄不在副本裡、經中轉看的別台會話、舊後端沒有欄位、來源沒有新版本', (tester) async {
    await phone(tester);
    final cases = <(String, Session, FakeApi, String?)>[
      ('不在副本裡', _session('/data/pool/replicas/r-10'), _fake(replica: _replica), null),
      ('經中轉', _session(_base), _fake(replica: _replica), 'r1'),
      ('舊後端', _session(_base), _fake(replica: () => _replica(fresh: false)), null),
      ('沒有新版本', _session(_base), _fake(replica: () => _replica(hasUpdate: false)), null),
    ];
    for (final (name, session, fake, relay) in cases) {
      await tester.pumpWidget(_screen(session, _Space(fake, relay: relay)));
      await _settle(tester);
      expect(_listQueries(fake), isNotEmpty, reason: name);
      expect(find.textContaining(_hint), findsNothing, reason: name);
      expect(find.text('更新'), findsNothing, reason: name);
      expect(_posts(fake), isEmpty, reason: name);
      await _close(tester);
    }
  });

  testWidgets('右側欄「Git」頂端有同一個提示（還沒讀到 git 狀態時也有），更新沒成功時改給「查看同步详情」', (tester) async {
    await phone(tester);
    final fake = _fake(replica: _replica, update: () => _conflict('dirty', '本地有未提交的改动与这次更新冲突'));
    inspectorViewOf('s1').value = defaultView.patch(tab: InspectorTab.git);
    await tester.pumpWidget(_screen(_session(_base), _Space(fake)));
    await _settle(tester);
    await tester.tap(find.bySemanticsLabel('打开右侧栏（详情、改动、文件、Git、终端）'));
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    final inGit = find.descendant(of: find.byType(GitPanel), matching: find.textContaining(_hint));
    expect(inGit, findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(GitPanel), matching: find.text('更新')));
    await _settle(tester);
    expect(_posts(fake), ['/pool/replicas/r-1/update']);
    // 已經在「Git」裡：不再給「在「Git」中处理」。
    final panel = find.byType(GitPanel);
    expect(find.descendant(of: panel, matching: find.textContaining('本地有未提交的改动与这次更新冲突')), findsOneWidget);
    expect(find.descendant(of: panel, matching: find.text('在「Git」中处理')), findsNothing);
    expect(find.descendant(of: panel, matching: find.text('查看同步详情')), findsOneWidget);
    await _close(tester);
  });

  testWidgets('提示元件：正在更新時沒有按鈕；結果與分叉的下一步照有沒有「Git」入口，都不指向更新或推送', (tester) async {
    await phone(tester);
    final taps = <String>[];
    Future<void> show({bool updating = false, bool diverged = false, PoolActionOutcome? outcome, bool git = true}) =>
        tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(fontFamily: testSans),
            builder: (context, child) => UiScale(
              touch: true,
              child: TapThemeScope(brightness: Brightness.light, child: child!),
            ),
            home: Align(
              alignment: Alignment.bottomCenter,
              child: PoolUpdateNote(
                serverName: 'dev-linux',
                updating: updating,
                diverged: diverged,
                outcome: outcome,
                onUpdate: () => taps.add('update'),
                onGit: git ? () => taps.add('git') : null,
                onDetail: () => taps.add('detail'),
                onClose: () => taps.add('close'),
              ),
            ),
          ),
        );

    // 讀屏：整條提示是一個會播報的節點、名稱是提示的文字；圖示只是裝飾，不讓整條變成「圖片」。
    final semantics = tester.ensureSemantics();
    await show();
    final node = tester.getSemantics(find.byType(PoolUpdateNote));
    expect(node.label, '$_hint。更新不会覆盖本地未提交的改动。');
    expect(node.flagsCollection.isLiveRegion, isTrue);
    expect(node.flagsCollection.isImage, isFalse);
    semantics.dispose();

    await show(updating: true);
    expect(find.text('正在更新「dev-linux」上的共享文件夹…'), findsOneWidget);
    expect(find.text('更新'), findsNothing);
    expect(find.bySemanticsLabel('忽略，这次不更新'), findsNothing);

    await show();
    await tester.tap(find.text('更新'));
    final dirty = poolUpdateErrorOutcome(_conflict('dirty', '本地改动与更新冲突'));
    await show(outcome: dirty);
    await tester.tap(find.text('在「Git」中处理'));
    await show(outcome: dirty, git: false);
    await tester.tap(find.text('查看同步详情'));
    // 已分叉：不給「更新」，「×」是「关闭提示」。
    await show(diverged: true);
    expect(find.textContaining(poolDivergedText), findsOneWidget);
    expect(find.text('更新'), findsNothing);
    expect(find.bySemanticsLabel('关闭提示'), findsOneWidget);
    await tester.tap(find.text('在「Git」中处理'));
    await show(diverged: true, git: false);
    await tester.tap(find.text('查看同步详情'));
    expect(taps, ['update', 'git', 'detail', 'git', 'detail']);
  });

  testWidgets('會話同步面板：切換成功後立刻刷新狀態列 Git 分支；同狀態例行更新保留上次結果，狀態種類改變時清除舊結果', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    var branch = 'feature-a';
    var sourceBranch = 'feature-b';
    var sourcePaused = false;
    var gitFetches = 0;
    Map<String, Object?> currentReplica() => {
      'id': 'r-1',
      'serverId': 'srv-a',
      'folderId': 'f-1',
      'name': 'api-core',
      'path': '$_base/',
      'state': 'ready',
      'epoch': 1,
      'createdAt': 1,
      'clonedAt': 2,
      'serverName': 'dev-linux',
      'remoteHead': 'abc1234',
      'branch': branch,
      'sourceBranch': sourceBranch,
      'sourceVersioned': true,
      'sourcePaused': sourcePaused,
      'head': 'abc1234',
      'hasUpdate': false,
      'needsConfirmation': false,
      'local': {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      'sourceChanged': false,
    };

    final fake = FakeApi()
      ..answer = (method, path) => switch ((method, Uri.parse(path).path)) {
        ('GET', '/sessions/s1/git') => () {
          gitFetches++;
          return {'repo': true, 'branch': branch, 'files': <Object>[]};
        }(),
        ('GET', '/pool/replicas') => {
          'replicas': [currentReplica()],
          'servers': [
            {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
          ],
          'writable': true,
        },
        ('GET', '/pool/replicas/r-1/pushes') => {'pushes': <Object>[]},
        ('GET', '/pool/servers/srv-a/available') => {
          'shares': [
            {'id': 'f-1', 'name': 'api-core', 'state': 'active', 'epoch': 1},
          ],
        },
        ('POST', '/pool/replicas/r-1/switch') => () {
          branch = 'feature-b';
          return {'replica': currentReplica(), 'result': 'switched', 'files': 1};
        }(),
        _ => null,
      };
    final space = _Space(fake);
    await tester.pumpWidget(_screen(_session(_base), space, visible: true));
    await tester.pump(const Duration(milliseconds: 200));
    // 推送初始 Git 狀態（feature-a）到狀態列。
    space.emit({'type': 'git', 'id': 's1', 'status': {'repo': true, 'branch': 'feature-a', 'files': <Object>[]}});
    await tester.pump();
    expect(find.bySemanticsLabel('分支：feature-a'), findsOneWidget);

    // 打開同步面板並切換分支。
    await tester.tap(find.bySemanticsLabel('共享同步状态：来源已切换到 feature-b，点击查看详情'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    final fetchesBefore = gitFetches;
    await tester.tap(find.text('切换到 feature-b'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    // 切換成功後立刻重讀 /sessions/s1/git，狀態列與面板皆已更新為 feature-b。
    expect(gitFetches, greaterThan(fetchesBefore));
    expect(find.bySemanticsLabel('分支：feature-a'), findsNothing);
    expect(find.bySemanticsLabel('分支：feature-b'), findsOneWidget);
    expect(find.descendant(of: find.byType(PoolSyncPopoverPanel), matching: find.text('feature-b')), findsOneWidget);
    final inPanel = find.descendant(
      of: find.byType(PoolSyncPopoverPanel),
      matching: find.text('已切换到分支 feature-b，改动 1 个文件'),
    );
    expect(inPanel, findsOneWidget);

    // 同狀態（ready）的例行推送更新：保留切換成功說明。
    space.emit({'type': 'pool', 'replicaId': 'r-1'});
    await tester.pump(const Duration(milliseconds: 250));
    expect(inPanel, findsOneWidget);

    // 狀態種類改變（ready → sourcePaused）：清掉上次切換的舊結果。
    sourcePaused = true;
    space.emit({'type': 'pool', 'replicaId': 'r-1'});
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('「dev-linux」当前不在任何分支上，已暂停同步'), findsOneWidget);
    expect(inPanel, findsNothing);

    await _close(tester);
  });
}
