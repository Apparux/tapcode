// 副本詳情頁的一鍵更新與推送：
// - 「同步概览」的「本地状态」：未提交的改動、領先、落後或來源有新版本；舊後端沒有 `local`、`sourceChanged` 時不顯示這一列，
//   也沒有「更新到最新」「推送本地改动」，照舊引導到會話或右側欄「Git」。
// - 「更新到最新」：只在本地沒有提交、單純落後時出現；成功寫改了幾個檔、已是最新；409 的 dirty、diverged、detached 都給
//   「打开会话」（沒有會話時「新建会话」），diverged 不指向「推送本地改动」。
// - 已分叉（本地有未推送的提交、來源有新版本）：不給「更新到最新」與「推送本地改动」，給到會話合併。
// - 「推送本地改动」：摘要、確認時可留空的提交說明、「正在推送…」、已寫回、nothing、behind 寫要先在會話中合併（不指向「更新到最新」）、
//   寫回衝突沿用「请前往「A 名称」处理冲突」的說明。
// - 推送前确认：列出要提交的檔（點開看差異）、已有的本地提交、同一副本裡的其他會話與疑似敏感檔；取消不推送並留著提交說明，
//   確認時帶回指紋，改動在確認後有變化時不推送、給「重新确认」；舊後端沒有這一步（404）時照舊直接推送。
// - 版面：狀態與操作在最上面，路徑、提交編號與檢查時間收在「详细信息」；沒有待確認的推送時不給「重新查询写回结果」。
// - 經中轉查看（writable=false）時唯讀，不顯示這兩個按鈕。
// - 「已更新到最新」「已推送并写回」之後來源又有新版本：收起這個結果，免得看起來像現在的狀態；寫回衝突仍留著。
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/pool.dart' show PoolBranchChoicePrompt, PoolReplica, poolDivergedText;
import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/pages/settings/pool_parts.dart' show PoolBranchChoiceCard;
import 'package:tap_code/pages/settings/pool_push_sheet.dart' show PoolPushConfirm;
import 'package:tap_code/pages/settings/pool_replica_detail.dart' show PoolReplicaDetailPage;
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show TapButton;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart' show Opener;
import 'settings_test.dart' show FakeSpace, FakeWorkspace, fakeInfo;
import 'test_now.dart';

class _PoolSpace extends FakeSpace {
  _PoolSpace(super.fake);

  final _listeners = <void Function(Map<String, dynamic>)>[];

  @override
  void listen(void Function(Map<String, dynamic> message) listener) => _listeners.add(listener);

  @override
  void unlisten(void Function(Map<String, dynamic> message) listener) => _listeners.remove(listener);

  /// 模擬後端送來的核心池事件（例如背景檢查發現來源有新版本）。
  void emit(Map<String, dynamic> message) {
    for (final fn in [..._listeners]) {
      fn(message);
    }
  }
}

class _PoolWorkspace extends FakeWorkspace {
  _PoolWorkspace(super.servers);

  late final _PoolSpace poolSpace = _PoolSpace(api);

  @override
  List<ServerSpace> get spaces => [poolSpace];
}

const _path = '/data/pool/replicas/r-1';

/// 一筆副本；[local] 是 `false` 時當作舊後端（沒有 `local` 也沒有 `sourceChanged`）。
Map<String, Object?> _replica({
  Object? local = const {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': true, 'unrelated': false},
  bool hasUpdate = false,
  bool sourceChanged = false,
  String? branch = 'main',
  String? sourceBranch,
  bool? sourceVersioned,
  bool? sourcePaused,
  String? sourceState,
  bool? branchFromSource,
}) => {
  'id': 'r-1',
  'serverId': 'srv-a',
  'folderId': 'f-1',
  'name': 'api-core',
  'path': _path,
  'state': 'ready',
  'epoch': 1,
  'createdAt': testNow - 600000,
  'clonedAt': testNow - 300000,
  'checkedAt': testNow - 120000,
  'serverName': 'dev-linux',
  'sourceEpoch': 1,
  'remoteHead': '1111111222222222333333344444444555555555',
  'branch': branch,
  'head': '1111111222222222333333344444444555555555',
  'hasUpdate': hasUpdate,
  'needsConfirmation': false,
  'latestPush': null,
  'sourceBranch': ?sourceBranch,
  'sourceVersioned': ?sourceVersioned,
  'sourcePaused': ?sourcePaused,
  'sourceState': ?sourceState,
  'branchFromSource': ?branchFromSource,
  if (local != false) ...{'local': local, 'sourceChanged': sourceChanged},
};

Map<String, Object?> _push(String state, {String? message, int? items}) => {
  'stream': 'st-$state',
  'replicaId': 'r-1',
  'state': state,
  'message': message,
  'createdAt': testNow - 1000,
  'updatedAt': testNow - 500,
  'commit': 'abcdef1234567890abcdef1234567890abcdef12',
  'items': items,
};

/// 打開設定的「共享文件夹」，[replica] 每次讀清單時給出那一筆（可以跟著測試改），[handler] 接更新與推送。
Future<_PoolWorkspace> _open(
  WidgetTester tester, {
  required Map<String, Object?> Function() replica,
  bool writable = true,
  bool desktop = true,
  List<Session> sessions = const [],
  void Function(Session session)? onOpenSession,
  void Function(PoolReplica replica)? onNewReplicaSession,
  void Function(WidgetTester tester)? beforeOpenDetail,
  Object? Function(String method, String path, Object? body)? handler,
}) async {
  final servers = Servers(
    MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
  );
  await servers.load();
  final workspace = _PoolWorkspace(Servers(MemoryStore()));
  workspace.poolSpace.capabilities = {'kernelPool': true};
  workspace.poolSpace.sessions = sessions;
  workspace.api.extra = (method, path, body) {
    if (method == 'GET' && path == '/info') return fakeInfo(capabilities: {'kernelPool': true});
    final own = handler?.call(method, path, body);
    if (own != null) return own;
    return switch ((method, path)) {
      ('GET', '/pool/shares') => {'shares': <Object>[], 'writable': writable},
      ('GET', '/pool/peers') => {'peers': <Object>[]},
      ('GET', '/pool/replicas') => {
        'replicas': [replica()],
        'servers': [
          {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
        ],
        'writable': writable,
      },
      ('GET', '/pool/servers/srv-a/available') => {
        'shares': [
          {'id': 'f-1', 'name': 'api-core', 'state': 'active', 'epoch': 1},
        ],
      },
      ('GET', '/pool/replicas/r-1/pushes') => {'pushes': <Object>[]},
      _ => null,
    };
  };
  tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
      builder: (context, child) => UiScale(
        touch: !desktop,
        child: TapThemeScope(brightness: Brightness.light, child: child!),
      ),
      home: Builder(
        builder: (context) => Opener(
          open: (ctx) => showSettings(
            ctx,
            workspace: workspace,
            prefs: Prefs.memory(),
            servers: servers,
            section: SectionId.sharedFolders,
            onOpenSession: onOpenSession,
            onNewReplicaSession: onNewReplicaSession,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump(const Duration(milliseconds: 100));
  beforeOpenDetail?.call(tester);
  // 進入 B2 副本頁：整列就是入口。
  await _tap(tester, find.text('api-core').first);
  expect(find.byType(PoolReplicaDetailPage), findsOneWidget);
  return workspace;
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

/// 展開「详细信息」（路徑、分支與提交、檢查時間）。
Future<void> _openDetails(WidgetTester tester) => _tap(tester, _inPage(find.text('详细信息')));

Finder _inPage(Finder finder) => find.descendant(of: find.byType(PoolReplicaDetailPage), matching: finder);

ApiError _conflict(String code, String message) => ApiError(message, 409, {'code': code, 'error': message});

void main() {
  testWidgets('本地狀態與更新到最新：改動 N 個文件、已是最新；能一鍵完成時不寫到「Git」拉取的說明', (tester) async {
    var updates = 0;
    var hasUpdate = true;
    await _open(
      tester,
      replica: () => _replica(
        local: {'dirty': 2, 'ahead': 0, 'behind': hasUpdate ? 3 : 0, 'canFastForward': true},
        hasUpdate: hasUpdate,
      ),
      handler: (method, path, body) {
        if (method == 'POST' && path == '/pool/replicas/r-1/update') {
          updates++;
          if (updates == 1) {
            hasUpdate = false;
            return {
              'replica': _replica(local: {'dirty': 2}),
              'result': 'updated',
              'files': 4,
            };
          }
          // 來源改了又改回：後端記下已是最新，之後讀清單也不再有新版本。
          hasUpdate = false;
          return {
            'replica': _replica(local: {'dirty': 2}),
            'result': 'up_to_date',
            'files': 0,
          };
        }
        if (method == 'POST' && path == '/pool/replicas/r-1/fetch') {
          return _replica(local: {'dirty': 2}, hasUpdate: true, sourceChanged: true);
        }
        return null;
      },
    );

    expect(_inPage(find.text('本地状态')), findsOneWidget);
    expect(_inPage(find.text('本地有 2 个未提交的改动')), findsOneWidget);
    expect(_inPage(find.text('落后来源 3 个提交')), findsOneWidget);
    expect(_inPage(find.text('从「dev-linux」取得最新版本并更新本地副本，不会覆盖本地未提交的改动。')), findsOneWidget);
    expect(find.textContaining('请在会话或右侧栏「Git」中拉取或合并'), findsNothing);
    // 已知有新版本、能一鍵更新：不必再檢查；也沒有待確認的推送可查。
    expect(_inPage(find.text('检查更新')), findsNothing);
    expect(_inPage(find.text('重新查询写回结果')), findsNothing);
    // 狀態與操作在最上面，路徑與提交編號收在「详细信息」。
    expect(
      tester.getTopLeft(_inPage(find.text('同步操作'))).dy,
      lessThan(tester.getTopLeft(_inPage(find.text('关联会话'))).dy),
    );
    expect(_inPage(find.text(_path)), findsNothing);
    await _openDetails(tester);
    expect(_inPage(find.text(_path)), findsOneWidget);
    expect(_inPage(find.text('main · 1111111')), findsOneWidget);

    await _tap(tester, _inPage(find.text('更新到最新')));
    expect(updates, 1);
    expect(_inPage(find.text('已更新到最新，改动 4 个文件')), findsOneWidget);
    // 已是最新：重讀之後不再有新版本，「更新到最新」收起來，本地狀態只剩未提交的改動。
    await tester.pump(const Duration(milliseconds: 100));
    expect(_inPage(find.text('更新到最新')), findsNothing);
    expect(_inPage(find.text('落后来源 3 个提交')), findsNothing);
    expect(_inPage(find.text('本地有 2 个未提交的改动')), findsOneWidget);

    // 來源又有改動（還不知道幾個提交），按下去後端回已是最新。剛才的「已更新到最新」在重讀到新版本時收起。
    hasUpdate = true;
    await _tap(tester, _inPage(find.text('检查更新')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_inPage(find.text('已更新到最新，改动 4 个文件')), findsNothing);
    await _tap(tester, _inPage(find.text('更新到最新')));
    expect(updates, 2);
    expect(_inPage(find.text('已是最新')), findsOneWidget);
  });

  testWidgets('更新 409 dirty：照後端的說明寫，給打开会话（工作目錄在副本裡的會話）', (tester) async {
    Session? opened;
    final session = Session.fromJson({
      'id': 's-1',
      'projectId': '',
      'title': '在副本里工作',
      'agent': 'claude',
      'createdAt': 5,
      'status': 'running',
      'directory': '$_path/src',
    });
    await _open(
      tester,
      replica: () => _replica(local: const {'dirty': 1, 'ahead': 0, 'behind': 0}, hasUpdate: true, sourceChanged: true),
      sessions: [session],
      onOpenSession: (s) => opened = s,
      handler: (method, path, body) {
        if (method == 'POST' && path == '/pool/replicas/r-1/update') {
          throw _conflict('dirty', '本地有未提交的改动与这次更新冲突：README.md');
        }
        return null;
      },
    );

    // 本地狀態：未提交的改動（不是提交，仍可一鍵更新），來源有新版本（還不知道幾個提交）。
    expect(_inPage(find.text('本地有 1 个未提交的改动')), findsOneWidget);
    expect(_inPage(find.text('来源有新版本')), findsOneWidget);

    // dirty：照後端的說明寫，附到會話或「Git」處理的說明與「打开会话」。
    await _tap(tester, _inPage(find.text('更新到最新')));
    expect(_inPage(find.text('无法更新到最新')), findsOneWidget);
    expect(_inPage(find.text('本地有未提交的改动与这次更新冲突：README.md')), findsOneWidget);
    expect(_inPage(find.text('请在该副本的会话或右侧栏「Git」中提交或暂存本地改动后再更新。')), findsOneWidget);
    // 讀屏：結果是一個會播報的節點（照標題、正文、說明的順序），「打开会话」另成按鈕；圖示不讓整條變成圖片。
    final semantics = tester.ensureSemantics();
    await tester.pump();
    final banner = tester.getSemantics(find.bySemanticsLabel(RegExp('^无法更新到最新')));
    expect(banner.label, '无法更新到最新\n本地有未提交的改动与这次更新冲突：README.md\n请在该副本的会话或右侧栏「Git」中提交或暂存本地改动后再更新。');
    expect(banner.flagsCollection.isLiveRegion, isTrue);
    expect(banner.flagsCollection.isImage, isFalse);
    expect(banner.flagsCollection.isButton, isFalse);
    expect(tester.getSemantics(find.bySemanticsLabel('打开会话')).flagsCollection.isButton, isTrue);
    semantics.dispose();
    await _tap(tester, _inPage(find.text('打开会话')));
    expect(opened?.id, 's-1');
    // 設定收起後 400ms 才釋放控制器。
    await tester.pump(const Duration(milliseconds: 500));
  });

  testWidgets('更新 409：diverged 寫要先在會話中合併、不指向推送；detached 寫切回分支；沒有會話時都給新建会话', (tester) async {
    var code = 'diverged';
    PoolReplica? started;
    await _open(
      tester,
      replica: () => _replica(local: const {'dirty': 0, 'ahead': 0, 'behind': 0}, hasUpdate: true, sourceChanged: true),
      onNewReplicaSession: (r) => started = r,
      handler: (method, path, body) {
        if (method == 'POST' && path == '/pool/replicas/r-1/update') {
          throw code == 'diverged'
              ? _conflict('diverged', '本地有 1 个尚未推送的提交，无法直接快进')
              : _conflict('detached', '本地副本未在追踪的分支上');
        }
        return null;
      },
    );

    // 還不知道分叉：本地沒有提交，照可以快進處理，給「更新到最新」。
    await _tap(tester, _inPage(find.text('更新到最新')));
    expect(_inPage(find.text('无法更新到最新')), findsOneWidget);
    expect(_inPage(find.text(poolDivergedText)), findsOneWidget);
    // 不照後端「无法直接快进」的原文寫，也不指向「推送本地改动」（推送同樣要先合併）。
    expect(_inPage(find.text('本地有 1 个尚未推送的提交，无法直接快进')), findsNothing);
    expect(_inPage(find.text('推送本地改动')), findsNothing);
    expect(_inPage(find.text('新建会话')), findsAtLeastNWidgets(1));

    // detached、沒有工作目錄在副本裡的會話：照後端的說明寫，給「新建会话」（沿用 B1 的入口）。
    code = 'detached';
    await _tap(tester, _inPage(find.text('更新到最新')));
    expect(_inPage(find.text('本地副本未在追踪的分支上')), findsOneWidget);
    expect(_inPage(find.text('请在该副本的会话或右侧栏「Git」中切换回追踪的分支后再更新。')), findsOneWidget);
    await _tap(tester, _inPage(find.text('新建会话')).last);
    expect(started?.id, 'r-1');
    await tester.pump(const Duration(milliseconds: 500));
  });

  testWidgets('已分叉（本地有未推送的提交、來源有新版本）：不給更新到最新與推送本地改动，給打开会话合併', (tester) async {
    Session? opened;
    final calls = <String>[];
    final session = Session.fromJson({
      'id': 's-1',
      'projectId': '',
      'title': '在副本里工作',
      'agent': 'claude',
      'createdAt': 5,
      'status': 'running',
      'directory': _path,
    });
    await _open(
      tester,
      replica: () =>
          _replica(local: const {'dirty': 1, 'ahead': 1, 'behind': 2, 'canFastForward': false}, hasUpdate: true),
      sessions: [session],
      onOpenSession: (s) => opened = s,
      handler: (method, path, body) {
        if (method == 'POST') calls.add(path);
        return null;
      },
    );

    expect(_inPage(find.text('领先来源 1 个提交')), findsOneWidget);
    expect(_inPage(find.text('落后来源 2 个提交')), findsOneWidget);
    // 概覽寫要先在會話中合併；兩個一鍵按鈕都不出現。
    expect(_inPage(find.text(poolDivergedText)), findsOneWidget);
    expect(_inPage(find.text('更新到最新')), findsNothing);
    expect(_inPage(find.text('推送本地改动')), findsNothing);
    expect(_inPage(find.text('提交说明（可留空）')), findsNothing);
    expect(_inPage(find.text('在该副本的会话中合并来源的新提交，完成后可在本页推送本地改动。')), findsOneWidget);
    expect(_inPage(find.text('检查更新')), findsOneWidget);

    await _tap(tester, _inPage(find.text('打开会话')));
    expect(opened?.id, 's-1');
    expect(calls, isEmpty);
    await tester.pump(const Duration(milliseconds: 500));
  });

  for (final desktop in [true, false]) {
    testWidgets('推送本地改动（${desktop ? '電腦' : '手機'}）：摘要與提交說明、正在推送、已寫回、nothing、behind 寫要先合併、寫回衝突', (tester) async {
      final bodies = <Object?>[];
      final updates = <String>[];
      var step = 0;
      final gate = Completer<void>();
      await _open(
        tester,
        desktop: desktop,
        replica: () => _replica(local: const {'dirty': 3, 'ahead': 2, 'behind': 0, 'canFastForward': true}),
        handler: (method, path, body) {
          if (method == 'POST' && path == '/pool/replicas/r-1/update') {
            updates.add(path);
            return {'replica': _replica(), 'result': 'updated', 'files': 1};
          }
          if (method == 'POST' && path == '/pool/replicas/r-1/push-preview') {
            return {
              'files': [
                {'path': 'README.md', 'change': 'modified'},
              ],
              'total': 3,
              'modified': 3,
              'ahead': 2,
              'fingerprint': 'fp',
            };
          }
          if (method == 'POST' && path == '/pool/replicas/r-1/push') {
            bodies.add(body);
            step++;
            return switch (step) {
              1 => gate.future.then<Object?>(
                (_) => {'replica': _replica(), 'committed': true, 'push': _push('synced', items: 5)},
              ),
              2 => throw _conflict('nothing', '没有可推送的改动'),
              3 => throw _conflict('behind', '来源有新版本，请先更新到最新；刚才的本地提交已保留'),
              _ => {
                'replica': _replica(),
                'committed': false,
                'push': _push('conflict', message: '「dev-linux」上的文件已变化：README.md'),
              },
            };
          }
          return null;
        },
      );

      expect(_inPage(find.text('将本地改动推送回「dev-linux」：3 个未提交的文件、2 个未推送的提交。未提交的改动会先全部提交。')), findsOneWidget);
      // 沒有新版本：沒有「更新到最新」；提交說明在確認時填。
      expect(_inPage(find.text('更新到最新')), findsNothing);
      expect(find.bySemanticsLabel('提交说明（可留空）'), findsNothing);
      Finder inSheet(Finder finder) => find.descendant(of: find.byType(PoolPushConfirm), matching: finder);
      Future<void> push({String? message}) async {
        await _tap(tester, _inPage(find.text('推送本地改动')));
        if (message != null) await tester.enterText(inSheet(find.byType(EditableText)), message);
        await _tap(tester, inSheet(find.text('提交全部修改并推送')));
        await tester.pump(const Duration(milliseconds: 300));
      }

      // 填好說明再取消：沒有推送，下次打開還在。
      await _tap(tester, _inPage(find.text('推送本地改动')));
      await tester.enterText(inSheet(find.byType(EditableText)), '修好登录');
      await _tap(tester, inSheet(find.text('取消')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(bodies, isEmpty);
      await _tap(tester, _inPage(find.text('推送本地改动')));
      expect(inSheet(find.text('修好登录')), findsOneWidget);
      await _tap(tester, inSheet(find.text('提交全部修改并推送')));
      await tester.pump(const Duration(milliseconds: 300));
      // 推送可能要幾十秒：按鈕寫「正在推送…」，其他動作停用。
      expect(_inPage(find.text('正在推送…')), findsOneWidget);
      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(bodies.first, {'message': '修好登录', 'expect': 'fp'});
      expect(_inPage(find.text('已推送并写回「dev-linux」（5 项改动）')), findsOneWidget);

      // 推送後清掉說明；留空時不送，由後端用預設說明；沒有可推送的改動時照後端的說明寫。
      await push();
      expect(bodies[1], {'expect': 'fp'});
      expect(_inPage(find.text('没有可推送的改动')), findsOneWidget);

      // behind：推送已帶著本地提交、本地其實已分叉，寫要先在會話中合併，不指向「更新到最新」（快進同樣做不到）。
      await push();
      expect(_inPage(find.text('无法推送')), findsOneWidget);
      expect(_inPage(find.text(poolDivergedText)), findsOneWidget);
      expect(_inPage(find.text('来源有新版本，请先更新到最新；刚才的本地提交已保留')), findsNothing);
      expect(_inPage(find.text('更新到最新')), findsNothing);
      expect(updates, isEmpty);

      // 寫回衝突也是 200：沿用「请前往「A 名称」处理冲突」的說明。
      await push();
      expect(_inPage(find.text('「dev-linux」有待处理的写回冲突')), findsOneWidget);
      expect(_inPage(find.textContaining('请前往「dev-linux」处理冲突；处理前仍可在本地副本继续工作。')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final desktop in [true, false]) {
    testWidgets('推送前确认（${desktop ? '電腦' : '手機'}）：列出要提交的檔、其他會話與疑似敏感檔，取消不推送；確認時帶回指紋，改動有變化時不推送', (tester) async {
      final bodies = <Object?>[];
      var previews = 0;
      var pushes = 0;
      await _open(
        tester,
        desktop: desktop,
        replica: () => _replica(local: const {'dirty': 3, 'ahead': 1, 'behind': 0, 'canFastForward': false}),
        handler: (method, path, body) {
          if (method == 'POST' && path == '/pool/replicas/r-1/push-preview') {
            previews++;
            return {
              'files': [
                {'path': '.env.local', 'change': 'added'},
                {'path': 'README.md', 'change': 'modified'},
                {'path': 'old.txt', 'change': 'deleted'},
              ],
              'total': 3,
              'added': 1,
              'modified': 1,
              'deleted': 1,
              'conflicted': 0,
              'ahead': 1,
              'otherSessions': 2,
              'fingerprint': 'fp-$previews',
            };
          }
          if (method == 'POST' && path == '/pool/replicas/r-1/push') {
            bodies.add(body);
            pushes++;
            if (pushes == 1) throw _conflict('changed', '要提交的改动在确认后有变化，请重新确认后再推送');
            return {'replica': _replica(), 'committed': true, 'push': _push('synced', items: 3)};
          }
          return null;
        },
      );
      Finder inSheet(Finder finder) => find.descendant(of: find.byType(PoolPushConfirm), matching: finder);

      // 先列出來：要提交的檔、已有的本地提交、同一副本裡的其他會話與疑似敏感檔；取消時不推送。
      await _tap(tester, _inPage(find.text('推送本地改动')));
      expect(find.byType(PoolPushConfirm), findsOneWidget);
      expect(find.text('正在推送…', skipOffstage: false), findsNothing, reason: '確認畫面開著時還沒開始推送');
      expect(inSheet(find.text('将提交以下 3 个文件的改动，连同已有的 1 个本地提交，并推送到「dev-linux」。')), findsOneWidget);
      expect(inSheet(find.text('新增 1 · 修改 1 · 删除 1')), findsOneWidget);
      expect(inSheet(find.text('另有 2 个会话正在使用这个副本，它们尚未提交的改动也会一起提交。')), findsOneWidget);
      expect(inSheet(find.textContaining('疑似包含凭据或密钥：.env.local')), findsOneWidget);
      expect(find.bySemanticsLabel('新增：.env.local，疑似包含凭据'), findsOneWidget);
      expect(find.bySemanticsLabel('修改：README.md'), findsOneWidget);
      expect(find.bySemanticsLabel('删除：old.txt'), findsOneWidget);
      await _tap(tester, inSheet(find.text('取消')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PoolPushConfirm), findsNothing);
      expect(bodies, isEmpty);

      // 確認：推送時帶回列出時的指紋；改動在確認後變了，後端不推送，頁面寫明要重新確認。
      await _tap(tester, _inPage(find.text('推送本地改动')));
      await _tap(tester, inSheet(find.text('提交全部修改并推送')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(bodies.single, {'expect': 'fp-2'});
      expect(_inPage(find.text('改动有变化，未推送')), findsOneWidget);

      // 結果旁邊就能「重新确认」：重新列出，照新的指紋推送。
      await _tap(tester, _inPage(find.text('重新确认')));
      await _tap(tester, inSheet(find.text('提交全部修改并推送')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(bodies.last, {'expect': 'fp-3'});
      expect(_inPage(find.text('已推送并写回「dev-linux」（3 项改动）')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('推送前确认點檔案就地展開差異：讀過不重讀，失敗可重試，已有變化時照後端的說明寫', (tester) async {
    final asked = <String>[];
    var broken = true;
    await _open(
      tester,
      desktop: false,
      replica: () => _replica(local: const {'dirty': 2, 'ahead': 0, 'behind': 0, 'canFastForward': false}),
      handler: (method, path, body) {
        if (method != 'POST' || path != '/pool/replicas/r-1/push-preview') return null;
        final file = (body! as Map)['path'] as String?;
        if (file == null) {
          return {
            'files': [
              {'path': '新 目录/说明.md', 'change': 'modified'},
              {'path': 'logo.png', 'change': 'added'},
            ],
            'total': 2,
            'added': 1,
            'modified': 1,
            'fingerprint': 'fp',
            'diffs': true,
          };
        }
        asked.add(file);
        if (file == 'logo.png') {
          if (broken) throw _conflict('changed', '此文件的改动已有变化，请重新确认');
          return {'path': file, 'kind': 'binary'};
        }
        return {
          'path': file,
          'kind': 'text',
          'diff': '--- a/x\n+++ b/x\n@@ -1 +1 @@\n-旧的一行\n+新的一行\n',
          'truncated': false,
        };
      },
    );
    await _tap(tester, _inPage(find.text('推送本地改动')));
    await _tap(tester, find.bySemanticsLabel('修改：新 目录/说明.md，查看差异'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(asked, ['新 目录/说明.md']);
    expect(find.textContaining('新的一行', findRichText: true), findsAtLeastNWidgets(1));
    // 收起再打開：不重讀。
    await _tap(tester, find.bySemanticsLabel('修改：新 目录/说明.md，查看差异'));
    expect(find.textContaining('新的一行', findRichText: true), findsNothing);
    await _tap(tester, find.bySemanticsLabel('修改：新 目录/说明.md，查看差异'));
    expect(asked.length, 1);

    await _tap(tester, find.bySemanticsLabel('新增：logo.png，查看差异'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('此文件的改动已有变化，请重新确认'), findsOneWidget);
    broken = false;
    await _tap(tester, find.text('重试'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('此文件的改动已有变化，请重新确认'), findsNothing);
    expect(find.textContaining('二进制'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('已推送并写回之後背景檢查發現來源有新版本：收起推送的結果；寫回衝突則留著', (tester) async {
    var hasUpdate = false;
    var conflict = false;
    final workspace = await _open(
      tester,
      replica: () => _replica(
        local: {'dirty': 1, 'ahead': 0, 'behind': 0, 'canFastForward': true},
        hasUpdate: hasUpdate,
        sourceChanged: hasUpdate,
      ),
      handler: (method, path, body) {
        if (method == 'POST' && path == '/pool/replicas/r-1/push') {
          return {
            'replica': _replica(),
            'committed': true,
            'push': conflict ? _push('conflict', message: '「dev-linux」上的文件已变化：README.md') : _push('synced', items: 1),
          };
        }
        return null;
      },
    );

    await _tap(tester, _inPage(find.text('推送本地改动')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_inPage(find.text('已推送并写回「dev-linux」（1 项改动）')), findsOneWidget);

    // 背景檢查：來源有新版本，後端送核心池事件、頁面重讀。
    hasUpdate = true;
    workspace.poolSpace.emit({'type': 'pool', 'replicaId': 'r-1'});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(_inPage(find.text('已推送并写回「dev-linux」（1 项改动）')), findsNothing);
    expect(_inPage(find.text('更新到最新')), findsOneWidget);

    // 寫回衝突仍待處理：來源再有新版本也不收起。
    hasUpdate = false;
    conflict = true;
    workspace.poolSpace.emit({'type': 'pool', 'replicaId': 'r-1'});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await _tap(tester, _inPage(find.text('推送本地改动')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_inPage(find.text('「dev-linux」有待处理的写回冲突')), findsOneWidget);
    hasUpdate = true;
    workspace.poolSpace.emit({'type': 'pool', 'replicaId': 'r-1'});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(_inPage(find.text('「dev-linux」有待处理的写回冲突')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('經中轉查看（writable=false）唯讀：不顯示更新到最新與推送本地改动', (tester) async {
    await _open(
      tester,
      writable: false,
      replica: () =>
          _replica(local: const {'dirty': 2, 'ahead': 1, 'behind': 3, 'canFastForward': false}, hasUpdate: true),
    );
    expect(_inPage(find.text('本地有 2 个未提交的改动')), findsOneWidget);
    expect(_inPage(find.text('更新到最新')), findsNothing);
    expect(_inPage(find.text('推送本地改动')), findsNothing);
    expect(_inPage(find.text('检查更新')), findsNothing);
  });

  testWidgets('舊後端沒有 local 與 sourceChanged：不顯示本地狀態與一鍵更新，照舊引導到會話或「Git」', (tester) async {
    await _open(tester, replica: () => _replica(local: false, hasUpdate: true));
    expect(_inPage(find.text('本地状态')), findsNothing);
    expect(_inPage(find.text('更新到最新')), findsNothing);
    expect(_inPage(find.text('推送本地改动')), findsNothing);
    expect(_inPage(find.text('来源有新版本，请在会话或右侧栏「Git」中拉取或合并，本地未提交的改动不会被覆盖。')), findsOneWidget);
    expect(_inPage(find.text('检查更新')), findsOneWidget);
  });

  testWidgets('非 main 分支：顯示實際分支名，不出現 origin/…；檢查之後寫明到會話或「Git」合併', (tester) async {
    await _open(
      tester,
      replica: () => _replica(
        local: false,
        hasUpdate: true,
        branch: 'feature-x',
        sourceBranch: 'feature-x',
        sourceVersioned: true,
      ),
      handler: (method, path, body) {
        if (method == 'POST' && path == '/pool/replicas/r-1/fetch') {
          return _replica(
            local: false,
            hasUpdate: true,
            branch: 'feature-x',
            sourceBranch: 'feature-x',
            sourceVersioned: true,
          );
        }
        return null;
      },
    );
    expect(_inPage(find.text('feature-x')), findsOneWidget);
    expect(_inPage(find.text('本地')), findsNothing);

    await _tap(tester, _inPage(find.text('检查更新')));
    expect(_inPage(find.text('来源有新版本，请在会话或右侧栏「Git」中拉取或合并，本地未提交的改动不会被覆盖。')), findsNWidgets(2));
    expect(_inPage(find.textContaining('origin/')), findsNothing);
  });

  testWidgets('非 Git 來源副本顯示「本地」標籤緊接分支名（在提交雜湊前），點擊顯示「来源文件夹未使用 Git」', (tester) async {
    await _open(
      tester,
      replica: () => _replica(branch: 'main', sourceBranch: 'main', sourceVersioned: false),
    );
    // 概覽就看得到標籤；提交雜湊在「详细信息」。
    expect(_inPage(find.bySemanticsLabel('本地，来源文件夹未使用 Git')), findsOneWidget);
    await _openDetails(tester);
    final localTagFinder = _inPage(find.bySemanticsLabel('本地，来源文件夹未使用 Git')).at(1);
    final commitFinder = _inPage(find.text(' · 1111111')).first;
    expect(localTagFinder, findsOneWidget);
    expect(commitFinder, findsOneWidget);
    // 「本地」標籤要緊接分支名，在提交雜湊左側。
    expect(tester.getTopLeft(localTagFinder).dx, lessThan(tester.getTopLeft(commitFinder).dx));
    await tester.tap(localTagFinder);
    await tester.pump();
    expect(find.text('来源文件夹未使用 Git'), findsOneWidget);
  });

  testWidgets('來源暫停（sourcePaused=true）：頂部橫幅說明一次不重複，更新與推送按鈕停用', (tester) async {
    await _open(
      tester,
      replica: () => _replica(
        branch: 'main',
        sourceBranch: 'main',
        sourcePaused: true,
        hasUpdate: true,
        local: const {'dirty': 1, 'ahead': 0, 'behind': 1, 'canFastForward': true, 'unrelated': false},
      ),
    );
    // 暫停句只在頂部橫幅出現一次；「详细信息」的「来源分支」寫「不在任何分支上」。
    expect(_inPage(find.text('「dev-linux」当前不在任何分支上，已暂停同步')), findsOneWidget);
    expect(_inPage(find.text('不在任何分支上')), findsNothing);
    await _openDetails(tester);
    expect(_inPage(find.text('不在任何分支上')), findsOneWidget);
    final updateBtn = tester.getSemantics(_inPage(find.text('更新到最新')));
    final pushBtn = tester.getSemantics(_inPage(find.text('推送本地改动')));
    expect(updateBtn.flagsCollection.isEnabled.toString(), endsWith('isFalse'));
    expect(pushBtn.flagsCollection.isEnabled.toString(), endsWith('isFalse'));
  });

  testWidgets('無共同歷史（local.unrelated=true）：不提示「合并」，只留橫幅一顆切換按鈕並保留原分支', (tester) async {
    var current = _replica(
      branch: 'main',
      sourceBranch: 'main',
      sourceVersioned: true,
      hasUpdate: true,
      local: const {'dirty': 0, 'ahead': 2, 'behind': 3, 'canFastForward': false, 'unrelated': true},
    );
    Object? switchBody;
    await _open(
      tester,
      replica: () => current,
      handler: (method, path, body) {
        if (method == 'POST' && path == '/pool/replicas/r-1/switch') {
          switchBody = body;
          current = _replica(
            branch: 'main',
            sourceBranch: 'main',
            sourceVersioned: true,
            hasUpdate: false,
            local: const {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
          );
          return {'replica': current, 'result': 'switched', 'files': 2, 'archivedBranch': 'main-old-1700000000'};
        }
        return null;
      },
    );
    expect(_inPage(find.textContaining('合并')), findsNothing);
    expect(_inPage(find.textContaining('git pull --rebase')), findsNothing);
    expect(_inPage(find.textContaining('没有共同历史')), findsAtLeastNWidgets(1));
    expect(_inPage(find.textContaining('改名保留')), findsAtLeastNWidgets(1));
    // 整頁只有橫幅上一顆「切换到 main」按鈕，不重複出現在「同步操作」。
    expect(_inPage(find.text('切换到 main')), findsOneWidget);
    await _tap(tester, _inPage(find.text('切换到 main')));
    expect(switchBody, {'branch': 'main'});
    expect(_inPage(find.textContaining('原分支的本地提交已保留在 main-old-1700000000')), findsOneWidget);
  });

  testWidgets('長分支名（60 字元）於 390 寬手機畫面：分支選擇卡與副本橫幅按鈕不溢出、保留完整讀屏名稱，短分支名維持行內外觀', (tester) async {
    const longSource = 'feature/2026-12-shared-folder-branch-sync-with-long-description';
    const longReplica = 'release/2026-12-previous-branch-snapshot-before-switch-archive';

    // 1. PoolBranchChoiceCard（開新會話的兩個分支按鈕）於 390 寬手機畫面不溢出且保留完整讀屏名稱。
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        home: UiScale(
          touch: true,
          child: TapThemeScope(
            brightness: Brightness.light,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  PoolBranchChoiceCard(
                    serverName: '笔记本',
                    prompt: const PoolBranchChoicePrompt(replicaBranch: longReplica, sourceBranch: longSource),
                    busy: false,
                    onFollow: () {},
                    onKeep: () {},
                  ),
                  PoolBranchChoiceCard(
                    serverName: '笔记本',
                    prompt: const PoolBranchChoicePrompt(replicaBranch: 'feature-a', sourceBranch: 'feature-b'),
                    busy: false,
                    onFollow: () {},
                    onKeep: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.bySemanticsLabel('切换到 $longSource'), findsOneWidget);
    expect(find.bySemanticsLabel('继续使用 $longReplica'), findsOneWidget);
    // 長分支按鈕改採撐滿寬度換行；短分支按鈕維持行內非 block 外觀。
    final longFollowBtn = tester.widget<TapButton>(find.widgetWithText(TapButton, '切换到 $longSource'));
    final longKeepBtn = tester.widget<TapButton>(find.widgetWithText(TapButton, '继续使用 $longReplica'));
    final shortFollowBtn = tester.widget<TapButton>(find.widgetWithText(TapButton, '切换到 feature-b'));
    final shortKeepBtn = tester.widget<TapButton>(find.widgetWithText(TapButton, '继续使用 feature-a'));
    expect(longFollowBtn.block, isTrue);
    expect(longKeepBtn.block, isTrue);
    expect(shortFollowBtn.block, isFalse);
    expect(shortKeepBtn.block, isFalse);

    // 2. 副本詳情「来源已切换到 …」橫幅（390 寬手機）不溢出且保留完整讀屏名稱。
    await _open(
      tester,
      desktop: false,
      replica: () => _replica(
        branch: longReplica,
        sourceBranch: longSource,
        sourceVersioned: true,
        local: const {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': false},
      ),
    );
    expect(tester.takeException(), isNull);
    expect(_inPage(find.bySemanticsLabel('切换到 $longSource')), findsOneWidget);

    // 3. 副本詳情「没有共同历史」橫幅（390 寬手機）不溢出且保留完整讀屏名稱。
    await _open(
      tester,
      desktop: false,
      replica: () => _replica(
        branch: longSource,
        sourceBranch: longSource,
        sourceVersioned: true,
        local: const {'dirty': 0, 'ahead': 1, 'behind': 1, 'canFastForward': false, 'unrelated': true},
      ),
    );
    expect(tester.takeException(), isNull);
    expect(_inPage(find.bySemanticsLabel('切换到 $longSource')), findsOneWidget);
  });

  testWidgets('副本詳情重新取得：409 封存確認（活動會話擋下、數字更新重問、directory_in_use 原位重試、成功顯示保留位置）與推送已放棄文案', (tester) async {
    var cloneStep = 0;
    final cloneBodies = <Map<String, Object?>>[];
    var currentReplica = {..._replica(), 'state': 'rebuilt', 'epoch': 1};

    await _open(
      tester,
      desktop: false,
      replica: () => currentReplica,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/replicas/r-1/pushes') {
          return {
            'pushes': [
              {
                'stream': 'st-ab',
                'replicaId': 'r-1',
                'state': 'resolved',
                'resolution': 'abandoned',
                'message': '已放弃这次写回，提交仍保留在共享历史中',
                'createdAt': testNow - 2000,
                'updatedAt': testNow - 1000,
              },
            ],
          };
        }
        if (method != 'POST' || path != '/pool/replicas/r-1/clone') return null;
        cloneBodies.add((body as Map).cast<String, Object?>());
        cloneStep++;
        if (cloneStep == 1) {
          throw const ApiError('来源已重建共享历史，本地副本有 1 个正在运行的会话。请先结束正在使用这个副本的会话，再重新取得副本。', 409, {
            'code': 'archive_confirmation_required',
            'epoch': 2,
            'archivePath': '/data/pool/replicas/r-1.old-100',
            'sessions': 1,
            'dirty': 2,
            'unpushed': [
              {'branch': 'feature-a', 'commits': 1},
            ],
          });
        }
        if (cloneStep == 2) {
          throw const ApiError('来源已重建共享历史，本地副本有 2 个未提交或未追踪的文件、1 个分支共 1 个未推送的提交。', 409, {
            'code': 'archive_confirmation_required',
            'epoch': 2,
            'archivePath': '/data/pool/replicas/r-1.old-100',
            'sessions': 0,
            'dirty': 2,
            'unpushed': [
              {'branch': 'feature-a', 'commits': 1},
            ],
          });
        }
        if (cloneStep == 3) {
          throw const ApiError('来源共享历史或本地副本改动在确认后有变化（当前有 3 个未提交或未追踪的文件、1 个分支共 2 个未推送的提交），请重新确认后再封存旧副本并重新取得。', 409, {
            'code': 'archive_confirmation_required',
            'epoch': 2,
            'archivePath': '/data/pool/replicas/r-1.old-100',
            'sessions': 0,
            'dirty': 3,
            'unpushed': [
              {'branch': 'feature-a', 'commits': 2},
            ],
          });
        }
        if (cloneStep == 4) {
          throw const ApiError('本地副本目录正在被其他程序占用，无法封存旧副本，请关闭占用该目录的程序或终端后重试', 409, {'code': 'directory_in_use'});
        }
        currentReplica = {..._replica(), 'state': 'ready', 'epoch': 2};
        return {
          ...currentReplica,
          'archivePath': '/data/pool/replicas/r-1.old-100',
          'archivedBranch': 'feature-a',
          'archivedTotal': 2,
        };
      },
    );

    // B 端推送紀錄與概覽皆顯示「已放弃写回」與 message。
    expect(_inPage(find.text('已放弃写回')), findsAtLeastNWidgets(1));
    expect(_inPage(find.text('已放弃这次写回，提交仍保留在共享历史中')), findsOneWidget);

    // 第 1 次點重新取得：sessions=1 只說明先結束會話，不給「封存并重新取得」。
    await _tap(tester, _inPage(find.text('重新取得')).first);
    expect(_inPage(find.textContaining('请先结束正在使用这个副本的会话')), findsOneWidget);
    expect(_inPage(find.text('封存并重新取得')), findsNothing);
    await _tap(tester, _inPage(find.text('关闭')));

    // 第 2 次點重新取得：顯示未提交、未推送分支與封存位置，按「封存并重新取得」送原樣數字。
    await _tap(tester, _inPage(find.text('重新取得')).first);
    expect(_inPage(find.text('未提交或未追踪的文件：2 个')), findsOneWidget);
    expect(_inPage(find.text('分支 feature-a：1 个未推送提交')), findsOneWidget);
    expect(_inPage(find.text('封存位置：/data/pool/replicas/r-1.old-100')), findsOneWidget);

    await _tap(tester, _inPage(find.text('封存并重新取得')));
    expect(cloneBodies.last['archiveConfirm'], {
      'epoch': 2,
      'sessions': 0,
      'dirty': 2,
      'unpushed': [
        {'branch': 'feature-a', 'commits': 1},
      ],
    });
    // 第 3 次回更新後的數字：原位更新並請使用者再看一次。
    expect(_inPage(find.text('未提交或未追踪的文件：3 个')), findsOneWidget);
    expect(_inPage(find.text('分支 feature-a：2 个未推送提交')), findsOneWidget);

    // 第 4 次回 directory_in_use：原位顯示錯誤，可再試一次。
    await _tap(tester, _inPage(find.text('封存并重新取得')));
    expect(_inPage(find.textContaining('本地副本目录正在被其他程序占用')), findsOneWidget);

    // 第 5 次成功：提示舊副本保留位置、分支與提交數。
    await _tap(tester, _inPage(find.text('封存并重新取得')));
    expect(cloneBodies.last['archiveConfirm'], {
      'epoch': 2,
      'sessions': 0,
      'dirty': 3,
      'unpushed': [
        {'branch': 'feature-a', 'commits': 2},
      ],
    });
    expect(_inPage(find.text('旧副本已保留在 /data/pool/replicas/r-1.old-100（分支 feature-a，共 2 个未推送提交）')), findsOneWidget);
  });

  testWidgets('來源暫停（paused_no_git）：副本詳情顯示找不到原 Git 倉庫與停用操作', (tester) async {
    await _open(
      tester,
      replica: () => _replica(
        branch: 'main',
        sourceBranch: 'main',
        sourceVersioned: true,
        sourcePaused: true,
        sourceState: 'paused_no_git',
      ),
    );
    expect(_inPage(find.text('「dev-linux」未找到原 Git 仓库，已暂停同步')), findsOneWidget);
    expect(_inPage(find.textContaining('找不到 .git')), findsOneWidget);
    await _openDetails(tester);
    expect(_inPage(find.text('未找到原 Git 仓库')), findsOneWidget);
    expect(_inPage(find.textContaining('游离状态')), findsNothing);
    final updateBtn = tester.getSemantics(_inPage(find.text('更新到最新')));
    final pushBtn = tester.getSemantics(_inPage(find.text('推送本地改动')));
    expect(updateBtn.flagsCollection.isEnabled.toString(), endsWith('isFalse'));
    expect(pushBtn.flagsCollection.isEnabled.toString(), endsWith('isFalse'));
  });

  testWidgets('來源暫停（paused_other）：副本詳情顯示一般暫停標題與說明，不寫不在任何分支上', (tester) async {
    await _open(
      tester,
      replica: () => _replica(
        branch: 'main',
        sourceBranch: 'main',
        sourceVersioned: true,
        sourcePaused: true,
        sourceState: 'paused_other',
      ),
    );
    expect(_inPage(find.text('「dev-linux」已暂停同步')), findsOneWidget);
    expect(_inPage(find.textContaining('游离状态')), findsNothing);
    expect(_inPage(find.text('不在任何分支上')), findsNothing);
  });

  testWidgets('未使用 Git 的共享加入 Git（來源在 main）：只拿掉本地標籤，不提示切換', (tester) async {
    await _open(
      tester,
      replica: () => _replica(
        branch: 'main',
        sourceBranch: 'main',
        sourceVersioned: true,
        sourcePaused: false,
        branchFromSource: true,
      ),
    );
    expect(_inPage(find.text('本地')), findsNothing);
    expect(_inPage(find.textContaining('来源已切换到')), findsNothing);
  });

  testWidgets('未使用 Git 的共享加入 Git（來源在 trunk）：不顯示本地標籤，提示切換並可切到 trunk', (tester) async {
    var current = _replica(
      branch: 'main',
      sourceBranch: 'trunk',
      sourceVersioned: true,
      sourcePaused: false,
      branchFromSource: true,
    );
    Object? switchBody;
    await _open(
      tester,
      replica: () => current,
      handler: (method, path, body) {
        if (method == 'POST' && path == '/pool/replicas/r-1/switch') {
          switchBody = body;
          current = _replica(
            branch: 'trunk',
            sourceBranch: 'trunk',
            sourceVersioned: true,
            sourcePaused: false,
            branchFromSource: true,
          );
          return {'replica': current, 'result': 'switched', 'files': 0};
        }
        return null;
      },
    );
    expect(_inPage(find.text('本地')), findsNothing);
    expect(_inPage(find.text('来源已切换到 trunk')), findsAtLeastNWidgets(1));
    await _tap(tester, _inPage(find.text('切换到 trunk')));
    expect(switchBody, {'branch': 'trunk'});
    expect(_inPage(find.textContaining('来源已切换到')), findsNothing);
  });

  testWidgets('來源離線：推送先記下並寫明，之後可取消；恢復連線後沒推成時寫明原因', (tester) async {
    const commit = 'abcdef1234567890abcdef1234567890abcdef12';
    Map<String, Object?> offline({int dirty = 1, int ahead = 0, Object? queued}) => {
      ..._replica(),
      'state': 'disconnected',
      'head': commit,
      'local': {'dirty': dirty, 'ahead': ahead, 'behind': 0, 'canFastForward': false},
      'queuedPush': queued,
    };
    final queued = {'commit': commit, 'branch': 'main', 'createdAt': testNow, 'error': null};
    var current = offline();
    Object? pushed;
    var cancels = 0;
    final workspace = await _open(
      tester,
      replica: () => current,
      handler: (method, path, body) {
        if (path != '/pool/replicas/r-1/push') return null;
        if (method == 'DELETE') {
          cancels++;
          current = offline(dirty: 0, ahead: 1);
          return const <String, Object?>{};
        }
        pushed = body;
        current = offline(dirty: 0, ahead: 1, queued: queued);
        return {'replica': current, 'committed': true, 'push': null, 'queued': queued};
      },
    );
    expect(_inPage(find.textContaining('当前未连接，会先记录')), findsOneWidget);
    await _tap(tester, _inPage(find.text('恢复连接后推送')));
    expect((pushed! as Map)['queue'], isTrue);
    expect(_inPage(find.text('等待「dev-linux」恢复连接后推送')), findsOneWidget);
    // 等待的橫幅已寫明，不另外顯示一則結果。
    expect(find.textContaining('已记录这次推送'), findsNothing);
    // 目前的改動都已記下：不再給推送。
    expect(_inPage(find.text('恢复连接后推送')), findsNothing);
    await _tap(tester, _inPage(find.text('取消推送')));
    expect(cancels, 1);
    expect(_inPage(find.text('等待「dev-linux」恢复连接后推送')), findsNothing);
    expect(_inPage(find.text('恢复连接后推送')), findsOneWidget);

    current = {
      ...offline(dirty: 0, ahead: 1, queued: {...queued, 'error': '来源有新的版本'}),
      'state': 'ready',
    };
    workspace.poolSpace.emit({'type': 'pool', 'replicaId': 'r-1', 'state': 'ready'});
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(_inPage(find.text('自动推送未完成')), findsOneWidget);
    expect(_inPage(find.text('来源有新的版本')), findsOneWidget);
    await _tap(tester, _inPage(find.text('关闭')));
    expect(cancels, 2);
  });

  testWidgets('B1 副本副行顯示會話數，B2 副本詳情列出「关联会话」且點擊可直接開啟會話', (tester) async {
    Session? openedSession;
    await _open(
      tester,
      replica: () => _replica(branch: 'main', sourceBranch: 'main', sourceVersioned: true),
      sessions: [
        Session.fromJson({
          'id': 's-run',
          'projectId': 'p-1',
          'agent': 'claude',
          'status': 'running',
          'name': '修复同步问题',
          'title': '修复同步问题',
          'createdAt': testNow - 120000,
          'poolReplicaId': 'r-1',
        }),
        Session.fromJson({
          'id': 's-done',
          'projectId': 'p-1',
          'agent': 'codex',
          'status': 'exited',
          'name': '补充测试',
          'title': '补充测试',
          'createdAt': testNow - 600000,
          'poolReplicaId': 'r-1',
        }),
      ],
      onOpenSession: (s) => openedSession = s,
      beforeOpenDetail: (t) {
        expect(find.textContaining('2 个会话'), findsOneWidget);
      },
    );
    expect(_inPage(find.text('关联会话（2）')), findsOneWidget);
    expect(_inPage(find.text('修复同步问题')), findsOneWidget);
    expect(_inPage(find.text('补充测试')), findsOneWidget);
    await _tap(tester, _inPage(find.text('修复同步问题')));
    expect(openedSession?.id, 's-run');
    await tester.pump(const Duration(milliseconds: 500));
  });

  testWidgets('B2 副本詳情的「关联会话」合併恢復接續的同一對話，只顯示最新一列與正確計數', (tester) async {
    Session? openedSession;
    await _open(
      tester,
      replica: () => _replica(branch: 'main', sourceBranch: 'main', sourceVersioned: true),
      sessions: [
        Session.fromJson({
          'id': 's-1',
          'projectId': 'p-1',
          'agent': 'claude',
          'status': 'exited',
          'name': '同步调试（第 1 次）',
          'title': '同步调试（第 1 次）',
          'createdAt': testNow - 400000,
          'agentSessionId': 'cli-chain-1',
          'poolReplicaId': 'r-1',
        }),
        Session.fromJson({
          'id': 's-2',
          'projectId': 'p-1',
          'agent': 'claude',
          'status': 'exited',
          'name': '同步调试（第 2 次）',
          'title': '同步调试（第 2 次）',
          'createdAt': testNow - 300000,
          'replaces': 's-1',
          'agentSessionId': 'cli-chain-1',
          'poolReplicaId': 'r-1',
        }),
        Session.fromJson({
          'id': 's-3',
          'projectId': 'p-1',
          'agent': 'claude',
          'status': 'exited',
          'name': '同步调试（第 3 次）',
          'title': '同步调试（第 3 次）',
          'createdAt': testNow - 200000,
          'replaces': 's-2',
          'agentSessionId': 'cli-chain-1',
          'poolReplicaId': 'r-1',
        }),
        Session.fromJson({
          'id': 's-4',
          'projectId': 'p-1',
          'agent': 'claude',
          'status': 'running',
          'name': '同步调试（最新）',
          'title': '同步调试（最新）',
          'createdAt': testNow - 100000,
          'replaces': 's-3',
          'agentSessionId': 'cli-chain-1',
          'poolReplicaId': 'r-1',
        }),
      ],
      onOpenSession: (s) => openedSession = s,
      beforeOpenDetail: (t) {
        expect(find.textContaining('1 个会话'), findsOneWidget);
      },
    );
    expect(_inPage(find.text('关联会话（1）')), findsOneWidget);
    expect(_inPage(find.text('同步调试（最新）')), findsOneWidget);
    expect(_inPage(find.text('同步调试（第 1 次）')), findsNothing);
    expect(_inPage(find.text('同步调试（第 2 次）')), findsNothing);
    expect(_inPage(find.text('同步调试（第 3 次）')), findsNothing);
    await _tap(tester, _inPage(find.text('同步调试（最新）')));
    expect(openedSession?.id, 's-4');
    await tester.pump(const Duration(milliseconds: 500));
  });
}
