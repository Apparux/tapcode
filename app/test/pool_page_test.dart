// 核心池 A 端畫面元件測試（A1 總覽、A2 三步向導、A3 詳情與寫回紀錄、A5 寫回衝突處理）：
// - 能力開關：未宣告 capabilities.kernelPool 時隱藏入口且不打 /pool/* 接口。
// - A1：空狀態、衝突置頂、中轉唯讀隱藏寫入按鈕、WS `{type:"pool"}` 與 `refresh:true` 自動重讀。
// - A2：預覽統計與疑似敏感檔「加入排除并重新扫描」、歷史邊界勾選把關、選擇對端並建立共享。
// - A3：暫停／恢復、重新關聯遇到 409 confirm_required 二次確認、撤銷與添加授權、重建歷史與停止共享、寫回紀錄分頁與提早清除恢復檔。
// - 添加其他執行內核（pool_invite.dart）：向導步驟 3 與 A3「添加执行内核」的「生成配对码」「新建访问凭据」出現條件、核准或建好
//   之後自動重讀 /pool/peers 直到新對象出現、逾時後手動刷新、經中轉查看時不顯示；本機網址只有本機連得到時的提醒。
// - B1：已連接而未配對（只用訪問凭据添加）的伺服器也查詢可用共享，換不成裝置的 device_required 原因顯示在該段。
// - A5：衝突項目與折疊區、restore 於無已寫入項時停用、送出帶 seen、409 conflict_changed 重載並提示、中轉唯讀停用操作。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/pool.dart' show PoolReplica;
import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/pages/settings/parts.dart' show ArmedDangerButton;
import 'package:tap_code/pages/settings/pool_detail.dart' show PoolConflictPage, PoolShareDetailPage;
import 'package:tap_code/pages/settings/pool_invite.dart' show poolInvitePoll, poolInvitePollTimes;
import 'package:tap_code/pages/settings/pool_replica_detail.dart' show PoolReplicaDetailPage;
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart' show Opener;
import 'settings_test.dart' show FakeApi, FakeSpace, FakeWorkspace, fakeInfo;
import 'test_now.dart';

class _PoolTestSpace extends FakeSpace {
  _PoolTestSpace(super.fake);

  final _listeners = <void Function(Map<String, dynamic>)>[];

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

class _PoolWorkspace extends FakeWorkspace {
  _PoolWorkspace(super.servers);

  late final _PoolTestSpace poolSpace = _PoolTestSpace(api);

  @override
  List<ServerSpace> get spaces => [poolSpace];
}

Map<String, Object?> _shareJson({
  String id = 'share-1',
  String name = 'api-core',
  String path = '/srv/api-core',
  String state = 'active',
  List<String> excludes = const ['node_modules/'],
  bool useGitignore = false,
  int epoch = 1,
  List<String> peers = const ['peer-b'],
  String? head = 'abcdef1234567890abcdef1234567890abcdef12',
  String? appliedCommit = 'abcdef1234567890abcdef1234567890abcdef12',
  String? blockedTx,
}) => {
  'id': id,
  'name': name,
  'path': path,
  'state': state,
  'excludes': excludes,
  'useGitignore': useGitignore,
  'epoch': epoch,
  'peers': peers,
  'head': head,
  'appliedCommit': appliedCommit,
  'blockedTx': blockedTx,
  'createdAt': testNow - 600000,
  'updatedAt': testNow - 60000,
};

Map<String, Object?> _peerJson({
  String backendId = 'peer-b',
  String name = 'mac-studio',
  String version = '0.4.2',
  bool deviceValid = true,
  String? serverId = 'srv-b',
  bool reverseCapable = true,
}) => {
  'backendId': backendId,
  'name': name,
  'version': version,
  'seenAt': testNow - 120000,
  'deviceValid': deviceValid,
  'serverId': ?serverId,
  'reverseCapable': reverseCapable,
};

Map<String, Object?> _txJson({
  String id = 'tx-1',
  String shareId = 'share-1',
  String state = 'recovery_required',
  String? resolution,
  String? newCommit = 'e4f8a1234567890e4f8a1234567890e4f8a12345',
  String? backendId = 'peer-b',
  bool writable = true,
  String? seen = 'seen-v1',
  bool artifacts = true,
  List<String> skipped = const [],
  List<Map<String, Object?>>? items,
}) => {
  'id': id,
  'shareId': shareId,
  'state': state,
  'resolution': resolution,
  'old': '1111111111111111111111111111111111111111',
  'new': newCommit,
  'backendId': backendId,
  'deviceId': 'dev-b',
  'session': 'sess-1',
  'stream': 'stream-1',
  'items':
      items ??
      [
        {
          'path': 'src/config.rs',
          'before': {'mode': 33188, 'oid': 'aaa', 'bytes': 120},
          'after': {'mode': 33188, 'oid': 'bbb', 'bytes': 180},
          'state': 'conflict',
          'reason': '「dev-linux」上的文件已变化：src/config.rs，请拉取后再推送',
          'currentBytes': 150,
          'currentModifiedAt': testNow - 120000,
        },
        {
          'path': 'added.txt',
          'before': null,
          'after': {'mode': 33188, 'oid': 'ccc', 'bytes': 42},
          'state': 'pending',
        },
      ],
  'message': null,
  'createdAt': testNow - 120000,
  'updatedAt': testNow - 60000,
  'writable': writable,
  'seen': seen,
  'skipped': skipped,
  'artifacts': artifacts,
  'artifactsExpireAt': testNow + 30 * 24 * 60 * 60 * 1000,
};

Future<({_PoolWorkspace workspace, FakeApi api, SettingsController controller})> _openPool(
  WidgetTester tester, {
  bool kernelPool = true,
  bool desktop = true,
  SectionId? section = SectionId.sharedFolders,
  void Function(PoolReplica replica)? onNewReplicaSession,
  ({String id, String name, bool conflict})? poolShare,
  Object? Function(String method, String path, Object? body)? handler,
  String address = 'http://fake',
}) async {
  final servers = Servers(MemoryStore([Server(id: 'b1', name: '本机', address: address, token: 't', device: 'd1')]));
  await servers.load();
  final workspace = _PoolWorkspace(Servers(MemoryStore()));
  // 「本机网址」照本機那一台的位址。
  workspace.poolSpace.server = Server(id: 'b1', name: '本机', address: address, token: 't', device: 'd1');
  workspace.poolSpace.capabilities = {'kernelPool': kernelPool};
  workspace.api.extra = (method, path, body) {
    if (method == 'GET' && path == '/info') {
      return fakeInfo(capabilities: {'kernelPool': kernelPool});
    }
    final res = handler?.call(method, path, body);
    if (res != null) return res;
    if (method == 'GET' && path == '/pool/replicas') {
      return {'replicas': <Object>[], 'servers': <Object>[], 'writable': true};
    }
    return null;
  };
  final prefs = Prefs.memory();
  SettingsController? captured;
  if (desktop) {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  } else {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }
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
            prefs: prefs,
            servers: servers,
            section: section,
            onNewReplicaSession: onNewReplicaSession,
            poolShare: poolShare,
            onReady: (c) => captured = c,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump(const Duration(milliseconds: 100));
  return (workspace: workspace, api: workspace.api, controller: captured!);
}

Future<void> _tapScroll(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

/// 向導步驟 2 的預覽：一個檔案。
const _onePreview = {
  'files': 1,
  'bytes': 1024,
  'excluded': 0,
  'tooLarge': 0,
  'unsupported': 0,
  'entries': [
    {'path': 'README.md', 'kind': 'file', 'bytes': 1024, 'executable': false},
  ],
};

/// 從總覽打開向導，填好路徑、看過預覽並勾選歷史邊界，停在步驟 3。
Future<void> _wizardToStep3(WidgetTester tester) async {
  await _tapScroll(tester, find.text('共享本地文件夹'));
  await tester.enterText(find.bySemanticsLabel('本机文件夹路径'), '/srv/my-proj');
  await tester.pump();
  await _tapScroll(tester, find.text('下一步：预览共享内容'));
  await _tapScroll(tester, find.text('我已了解对方可读取共享后的可达历史，且新增排除规则无法撤回历史内容'));
  await _tapScroll(tester, find.text('下一步：选择执行内核'));
}

void main() {
  testWidgets('未開啟核心池（capabilities.kernelPool=false）時隱藏入口且不呼叫 /pool/*', (tester) async {
    final opened = await _openPool(tester, kernelPool: false, section: SectionId.machine);
    expect(find.text('共享文件夹'), findsNothing);
    expect(opened.api.requests.where((r) => r.$2.startsWith('/pool/')), isEmpty);
  });

  testWidgets('A1 總覽：衝突置頂、中轉唯讀隱藏寫入按鈕、收到 pool 事件自動重讀', (tester) async {
    var listCalls = 0;
    var shares = [
      _shareJson(id: 's1', name: 'api-core', path: '/srv/api-core', state: 'active'),
      _shareJson(
        id: 's2',
        name: 'tap-code-docs',
        path: '/srv/tap-code-docs',
        state: 'blocked',
        blockedTx: 'tx-blocked',
      ),
    ];
    var writable = true;

    final opened = await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          listCalls++;
          return {'shares': shares, 'writable': writable};
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        return null;
      },
    );

    expect(listCalls, 1);
    expect(find.text('tap-code-docs'), findsOneWidget);
    expect(find.text('api-core'), findsOneWidget);
    expect(find.text('处理冲突'), findsOneWidget);
    expect(find.text('共享本地文件夹'), findsOneWidget);
    // 衝突項目應排在正常項目之前。
    expect(tester.getTopLeft(find.text('tap-code-docs')).dy, lessThan(tester.getTopLeft(find.text('api-core')).dy));
    expect(opened.controller.poolHasConflict, isTrue);
    // 卡片本體與「处理冲突」按鈕應各自擁有獨立語意節點，避免外層合併按鈕焦點。
    expect(find.bySemanticsLabel('共享文件夹 tap-code-docs，写回冲突，已封锁，点击查看详情'), findsOneWidget);
    expect(find.bySemanticsLabel('处理 tap-code-docs 的写回冲突'), findsOneWidget);

    // 收到單筆 pool 事件與 refresh:true 都應重新載入。
    shares = [_shareJson(id: 's1', name: 'api-core', path: '/srv/api-core', state: 'active')];
    opened.workspace.poolSpace.emit({'type': 'pool', 'shareId': 's2', 'tx': 'tx-blocked', 'state': 'synced'});
    await tester.pump(const Duration(milliseconds: 100));
    expect(listCalls, 2);
    expect(find.text('tap-code-docs'), findsNothing);
    expect(opened.controller.poolHasConflict, isFalse);

    writable = false;
    opened.workspace.poolSpace.emit({'type': 'pool', 'refresh': true});
    await tester.pump(const Duration(milliseconds: 100));
    expect(listCalls, 3);
    expect(find.text('共享本地文件夹'), findsNothing);
    expect(find.textContaining('仅直接连接该执行内核时可管理共享文件夹'), findsOneWidget);
  });

  testWidgets('A2 三步向導：預覽敏感檔一鍵排除重掃、歷史邊界把關、選擇對端並建立共享', (tester) async {
    final previewCalls = <Map<String, Object?>>[];
    Map<String, Object?>? createdBody;
    var created = false;

    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': created ? [_shareJson(id: 's-new', name: 'my-proj', path: '/srv/my-proj')] : <Object?>[],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'POST' && path == '/pool/shares/preview') {
          final map = (body! as Map).cast<String, Object?>();
          previewCalls.add(map);
          final excludes = (map['excludes'] as List).cast<String>();
          final hasProdEnv = excludes.contains('config/.env.prod');
          return {
            'files': hasProdEnv ? 2 : 3,
            'bytes': 4096,
            'excluded': hasProdEnv ? 2 : 1,
            'tooLarge': 0,
            'unsupported': 0,
            'entries': [
              {'path': 'README.md', 'kind': 'file', 'bytes': 1024, 'executable': false},
              {'path': 'run.sh', 'kind': 'file', 'bytes': 256, 'executable': true},
              if (!hasProdEnv) {'path': 'config/.env.prod', 'kind': 'file', 'bytes': 128, 'executable': false},
            ],
          };
        }
        if (method == 'POST' && path == '/pool/shares') {
          createdBody = (body! as Map).cast<String, Object?>();
          created = true;
          return _shareJson(id: 's-new', name: 'my-proj', path: '/srv/my-proj');
        }
        if (method == 'GET' && path == '/pool/shares/s-new') {
          return {
            ..._shareJson(id: 's-new', name: 'my-proj', path: '/srv/my-proj'),
            'transactions': <Object?>[],
            'writable': true,
          };
        }
        if (method == 'GET' && path.startsWith('/pool/shares/s-new/transactions')) {
          return {'transactions': <Object?>[], 'nextBefore': null};
        }
        return null;
      },
    );

    expect(find.text('尚未共享任何文件夹'), findsOneWidget);
    await _tapScroll(tester, find.text('共享本地文件夹'));

    // Step 1：填入路徑（名稱自動帶出 my-proj）
    await tester.enterText(find.bySemanticsLabel('本机文件夹路径'), '/srv/my-proj');
    await tester.pump();
    await _tapScroll(tester, find.text('下一步：预览共享内容'));

    // Step 2：顯示預覽與敏感檔提醒（同時出現在敏感檔橫幅與預覽清單）
    expect(previewCalls, hasLength(1));
    expect(previewCalls[0]['useGitignore'], isTrue);
    expect(find.textContaining('检测到 1 个疑似包含凭据或密钥的文件将纳入共享'), findsOneWidget);
    expect(find.textContaining('config/.env.prod'), findsNWidgets(2));

    // 點擊「加入排除并重新扫描」
    await _tapScroll(tester, find.text('加入排除并重新扫描'));
    expect(previewCalls, hasLength(2));
    expect((previewCalls[1]['excludes'] as List), contains('config/.env.prod'));
    expect(find.textContaining('检测到 1 个疑似包含凭据或密钥的文件将纳入共享'), findsNothing);

    // 未勾選歷史邊界前「下一步：选择执行内核」不可點擊
    await _tapScroll(tester, find.text('下一步：选择执行内核'));
    expect(find.text('选择授权的执行内核'), findsNothing);

    // 勾選歷史邊界後進入 Step 3
    await _tapScroll(tester, find.text('我已了解对方可读取共享后的可达历史，且新增排除规则无法撤回历史内容'));
    await _tapScroll(tester, find.text('下一步：选择执行内核'));

    // Step 3：勾選對端並開啟共享
    expect(find.text('mac-studio'), findsOneWidget);
    await _tapScroll(tester, find.text('mac-studio'));
    await _tapScroll(tester, find.text('开启共享'));
    await tester.pump(const Duration(milliseconds: 300));

    expect(createdBody, isNotNull);
    expect(createdBody!['path'], '/srv/my-proj');
    expect(createdBody!['name'], 'my-proj');
    expect(createdBody!['useGitignore'], isTrue);
    expect(createdBody!['peers'], ['peer-b']);
    expect(find.text('已开启共享，已生成初始快照'), findsOneWidget);
  });

  testWidgets('A2 Windows 执行内核：浏览时切换磁盘，选到 D 盘的文件夹', (tester) async {
    final previewCalls = <Map<String, Object?>>[];
    final listed = <String>[];
    Map<String, Object?> listing(String path, String? parent, List<String> names) => {
      'path': path,
      'parent': parent,
      'entries': [
        for (final name in names)
          {'name': name, 'path': path.endsWith(r'\') ? '$path$name' : '$path\\$name', 'git': false},
      ],
      'truncated': false,
      'roots': [r'C:\', r'D:\'],
    };
    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') return {'shares': <Object?>[], 'writable': true};
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/fs/suggest') {
          return {'home': r'C:\Users\me', 'recent': <Object?>[], 'repos': <Object?>[]};
        }
        if (method == 'GET' && path.startsWith('/fs/list')) {
          final target = Uri.parse('http://fake$path').queryParameters['path'] ?? '';
          listed.add(target);
          return switch (target) {
            r'C:\Users\me' => listing(r'C:\Users\me', r'C:\Users', ['Documents']),
            r'D:\' => listing(r'D:\', null, ['code', 'Games']),
            r'D:\code' => listing(r'D:\code', r'D:\', const []),
            _ => null,
          };
        }
        if (method == 'POST' && path == '/pool/shares/preview') {
          previewCalls.add((body! as Map).cast<String, Object?>());
          return _onePreview;
        }
        return null;
      },
    );

    await _tapScroll(tester, find.text('共享本地文件夹'));
    await _tapScroll(tester, find.text('浏览…'));
    await _tapScroll(tester, find.text('浏览目录'));
    expect(listed, [r'C:\Users\me']);
    expect(find.text(r'C:\Users\me'), findsOneWidget);
    // 磁碟一列：正在瀏覽的 C 盤亮著，點 D 盤換過去。
    expect(find.bySemanticsLabel('磁盘'), findsOneWidget);
    await _tapScroll(tester, find.text('D:'));
    expect(listed.last, r'D:\');
    await _tapScroll(tester, find.text('code'));
    expect(listed.last, r'D:\code');
    await _tapScroll(tester, find.text('选这个'));

    // 名稱照 Windows 路徑的最後一段帶出，絕對路徑的檢查也認得 D:\。
    await _tapScroll(tester, find.text('下一步：预览共享内容'));
    expect(find.text('请提供文件夹的绝对路径'), findsNothing);
    expect(previewCalls, hasLength(1));
    expect(previewCalls.single['path'], r'D:\code');
  });

  testWidgets('A2 Windows 执行内核：磁盘根目录不能共享', (tester) async {
    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') return {'shares': <Object?>[], 'writable': true};
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        return null;
      },
    );
    await _tapScroll(tester, find.text('共享本地文件夹'));
    await tester.enterText(find.bySemanticsLabel('本机文件夹路径'), r'D:\');
    await tester.pump();
    await tester.enterText(find.bySemanticsLabel('共享显示名称'), 'disk');
    await tester.pump();
    await _tapScroll(tester, find.text('下一步：预览共享内容'));
    expect(find.text('不能共享磁盘根目录'), findsOneWidget);
  });

  testWidgets('A3 詳情：暫停恢復、重新關聯 409 confirm_required、重建歷史、分頁與提早清除恢復檔', (tester) async {
    var share = _shareJson(id: 's1', name: 'api-core', path: '/srv/api-core', state: 'active', epoch: 1);
    var relinkConfirmed = false;
    var rebuilt = false;
    var cleared = false;
    final patchBodies = <Map<String, Object?>>[];

    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [share],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/shares/s1') {
          return {...share, 'transactions': <Object?>[], 'writable': true};
        }
        if (method == 'GET' && path == '/pool/shares/s1/transactions?limit=20') {
          return {
            'transactions': [
              _txJson(id: 'tx-resolved', shareId: 's1', state: 'resolved', resolution: 'keep_a', artifacts: !cleared),
            ],
            'nextBefore': '1000:tx-resolved',
          };
        }
        if (method == 'GET' && path == '/pool/shares/s1/transactions?limit=20&before=1000%3Atx-resolved') {
          return {
            'transactions': [
              _txJson(id: 'tx-older', shareId: 's1', state: 'synced', newCommit: '9999999abcdef', artifacts: false),
            ],
            'nextBefore': null,
          };
        }
        if (method == 'GET' && path == '/pool/shares/s1/transactions/tx-resolved') {
          return _txJson(
            id: 'tx-resolved',
            shareId: 's1',
            state: 'resolved',
            resolution: 'keep_a',
            artifacts: !cleared,
            skipped: const ['src/config.rs'],
          );
        }
        if (method == 'DELETE' && path == '/pool/shares/s1/transactions/tx-resolved/artifacts') {
          cleared = true;
          return <String, Object?>{};
        }
        if (method == 'PATCH' && path == '/pool/shares/s1') {
          final map = (body! as Map).cast<String, Object?>();
          patchBodies.add(map);
          if (map['path'] != null && map['confirm'] != true) {
            throw const ApiError('此目录与原来共享的内容不同，确认后以此目录为准', 409, {
              'code': 'confirm_required',
              'error': '此目录与原来共享的内容不同，确认后以此目录为准',
            });
          }
          if (map['path'] != null && map['confirm'] == true) {
            relinkConfirmed = true;
            share = {...share, 'path': map['path']!};
          }
          if (map['state'] != null) {
            share = {...share, 'state': map['state']!};
          }
          return share;
        }
        if (method == 'POST' && path == '/pool/shares/s1/rebuild') {
          rebuilt = true;
          share = {...share, 'epoch': 2};
          return share;
        }
        return null;
      },
    );

    // 進入 A3 詳情頁
    await _tapScroll(tester, find.text('api-core'));
    expect(find.text('第 1 代'), findsOneWidget);

    // 暫停與恢復
    await _tapScroll(tester, find.text('暂停共享…'));
    expect(find.textContaining('已经复制到其他执行内核的数据无法收回'), findsOneWidget);
    await _tapScroll(tester, find.text('确认暂停共享'));
    expect(find.text('恢复共享'), findsOneWidget);
    await _tapScroll(tester, find.text('恢复共享'));
    expect(find.text('暂停共享…'), findsOneWidget);

    // 重新關聯遇 409 confirm_required 後以 0.6s 確認鍵確認
    await _tapScroll(tester, find.text('重新关联…'));
    await tester.enterText(find.bySemanticsLabel('重新关联的本机路径'), '/srv/api-core-moved');
    await tester.pump();
    await _tapScroll(tester, find.text('保存路径'));
    expect(find.text('此目录与原来共享的内容不同，确认后以此目录为准'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 700));
    await _tapScroll(tester, find.text('确认以此目录为准'));
    expect(relinkConfirmed, isTrue);
    expect(find.text('/srv/api-core-moved'), findsOneWidget);

    // 寫回紀錄分頁 + 展開明細 + 提早清除恢復檔
    await _tapScroll(tester, find.text('加载更多记录'));
    expect(find.text('9999999'), findsOneWidget);
    await _tapScroll(tester, find.text('已处理'));
    expect(find.text('提早清除恢复文件'), findsOneWidget);
    await _tapScroll(tester, find.text('提早清除恢复文件'));
    await tester.pump(const Duration(milliseconds: 700));
    await _tapScroll(tester, find.text('清除恢复文件'));
    expect(cleared, isTrue);

    // 重建歷史確認框寫明已複製資料收不回來
    await _tapScroll(tester, find.text('重建共享历史'));
    expect(find.textContaining('已经复制到其他执行内核的数据无法收回'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 700));
    await _tapScroll(tester, find.text('重建共享历史').last);
    expect(rebuilt, isTrue);
    expect(find.text('第 2 代'), findsOneWidget);
  });

  testWidgets('A5 衝突處理：帶 seen 送出、409 conflict_changed 重載並提示、處理成功與提早清除恢復檔', (tester) async {
    var seenVersion = 'seen-v1';
    var resolved = false;
    var staleReturned = false;
    final resolveBodies = <Map<String, Object?>>[];

    await _openPool(
      tester,
      desktop: false,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [
              _shareJson(
                id: 's1',
                name: 'tap-code-docs',
                path: '/srv/docs',
                state: resolved ? 'active' : 'blocked',
                blockedTx: resolved ? null : 'tx-c1',
              ),
            ],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/shares/s1/transactions/tx-c1') {
          return _txJson(
            id: 'tx-c1',
            shareId: 's1',
            state: resolved ? 'resolved' : 'recovery_required',
            resolution: resolved ? 'keep_a' : null,
            seen: resolved ? null : seenVersion,
            skipped: resolved ? const ['src/config.rs'] : const [],
            artifacts: true,
          );
        }
        if (method == 'POST' && path == '/pool/shares/s1/transactions/tx-c1/resolve') {
          final map = (body! as Map).cast<String, Object?>();
          resolveBodies.add(map);
          if (!staleReturned) {
            staleReturned = true;
            seenVersion = 'seen-v2';
            throw const ApiError('冲突内容已变化，请重新查看', 409, {'code': 'conflict_changed', 'error': '冲突内容已变化，请重新查看'});
          }
          resolved = true;
          return {
            'id': 'tx-c1',
            'state': 'resolved',
            'resolution': map['action'],
            'head': 'fedcba9876543210',
            'skipped': ['src/config.rs'],
          };
        }
        return null;
      },
    );

    // 手機版從 A1 直接點擊「处理冲突」進入 A5
    await _tapScroll(tester, find.text('处理冲突'));
    expect(find.text('写回已停止 · 共享文件夹已封锁'), findsOneWidget);
    expect(find.text('src/config.rs'), findsOneWidget);
    expect(find.text('本机文件已被修改'), findsOneWidget);
    expect(find.textContaining('请拉取后再推送'), findsNothing);
    expect(find.textContaining('本机修改于 2分钟前'), findsOneWidget);
    expect(find.text('本机目录尚未改动，无需撤销。'), findsOneWidget);

    // 選擇「保留本机的版本」並確認 → 首次回 409 conflict_changed
    await _tapScroll(tester, find.text('保留本机的版本'));
    await _tapScroll(tester, find.text('确认处理并恢复同步'));
    await _tapScroll(tester, find.text('确认保留本机的版本'));

    expect(resolveBodies, hasLength(1));
    expect(resolveBodies.first, {'action': 'keep_a', 'seen': 'seen-v1'});
    expect(find.text('冲突内容已变化，请重新查看'), findsOneWidget);

    // 重載拿到 seen-v2 後再次送出 → 成功解除封鎖並顯示提早清除恢復檔入口
    await _tapScroll(tester, find.text('保留本机的版本'));
    await _tapScroll(tester, find.text('确认处理并恢复同步'));
    await _tapScroll(tester, find.text('确认保留本机的版本'));

    expect(resolveBodies, hasLength(2));
    expect(resolveBodies[1], {'action': 'keep_a', 'seen': 'seen-v2'});
    expect(find.text('该目录的写回冲突已处理完成，同步已恢复'), findsOneWidget);
    expect(find.text('提早清除恢复文件'), findsOneWidget);
  });

  testWidgets('A5 逐檔選擇：對照差異、每個衝突各選一方，混合時帶 theirs、全部採用對方時改送 apply_b', (tester) async {
    Map<String, Object?> conflict(String path, {bool selectable = true, int at = 1000}) => {
      'path': path,
      'before': {'mode': 33188, 'oid': 'aaa', 'bytes': 120},
      'after': {'mode': 33188, 'oid': 'bbb', 'bytes': 180},
      'state': 'conflict',
      'reason': '「dev-linux」上的文件已变化：$path，请拉取后再推送',
      'currentBytes': 150,
      'currentModifiedAt': at,
      'selectable': selectable,
    };
    var items = [conflict('lib/a.dart'), conflict('lib/b.dart')];
    var seen = 'seen-v1';
    var stale = true;
    final bodies = <Map<String, Object?>>[];
    final compared = <String>[];
    await _openPool(
      tester,
      desktop: false,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [_shareJson(id: 's1', name: 'docs', path: '/srv/docs', state: 'blocked', blockedTx: 'tx-e')],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/shares/s1/transactions/tx-e') {
          return _txJson(id: 'tx-e', shareId: 's1', seen: seen, items: items);
        }
        if (method == 'GET' && path.startsWith('/pool/shares/s1/transactions/tx-e/diff?path=')) {
          compared.add(Uri.parse(path).queryParameters['path']!);
          return compared.length == 1
              ? {'path': 'lib/a.dart', 'kind': 'text', 'diff': '@@ -1 +1 @@\n-本机这一行\n+推送这一行\n', 'truncated': false}
              : {'path': 'lib/b.dart', 'kind': 'binary', 'diff': '', 'truncated': false};
        }
        if (method == 'POST' && path == '/pool/shares/s1/transactions/tx-e/resolve') {
          bodies.add((body! as Map).cast<String, Object?>());
          if (stale) {
            // 送出前 b 又被改過：只有它要重新選擇。
            stale = false;
            seen = 'seen-v2';
            items = [conflict('lib/a.dart'), conflict('lib/b.dart', at: 2000)];
            throw const ApiError('冲突内容已变化，请重新查看', 409, {'code': 'conflict_changed', 'error': '冲突内容已变化，请重新查看'});
          }
          return {
            'id': 'tx-e',
            'state': 'resolved',
            'resolution': 'keep_a',
            'skipped': ['lib/b.dart'],
            'theirs': ['lib/a.dart'],
          };
        }
        return null;
      },
    );
    await _tapScroll(tester, find.text('处理冲突'));

    await _tapScroll(tester, find.text('查看差异').first);
    expect(find.textContaining('本机这一行', findRichText: true), findsOneWidget);
    expect(find.textContaining('推送这一行', findRichText: true), findsOneWidget);
    await _tapScroll(tester, find.text('查看差异').last);
    expect(find.text('二进制文件，无法显示差异。'), findsOneWidget);
    expect(compared, ['lib/a.dart', 'lib/b.dart']);

    // 選了一個還不能送出；兩個都採用對方就是整批採用對方的版本。
    final theirs = find.text('采用对方');
    await _tapScroll(tester, theirs.first);
    expect(find.text('还有 1 个冲突文件未选择版本。'), findsOneWidget);
    await _tapScroll(tester, find.text('确认处理并恢复同步'));
    expect(find.text('确认按选择处理'), findsNothing);
    await _tapScroll(tester, theirs.last);
    await _tapScroll(tester, find.text('确认处理并恢复同步'));
    expect(find.textContaining('2 个采用「mac-studio」的版本'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 700));
    await _tapScroll(tester, find.text('确认按选择处理'));
    expect(bodies.single, {'action': 'apply_b', 'seen': 'seen-v1'});

    // 內容變了的那一個要重新選擇，另一個的選擇還在。
    await _tapScroll(tester, find.text('逐个文件选择'));
    expect(find.text('还有 1 个冲突文件未选择版本。'), findsOneWidget);
    await _tapScroll(tester, find.text('保留本机').last);
    await _tapScroll(tester, find.text('确认处理并恢复同步'));
    expect(find.textContaining('1 个采用「mac-studio」的版本，1 个保留本机内容'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 700));
    await _tapScroll(tester, find.text('确认按选择处理'));
    expect(bodies.last, {
      'action': 'keep_a',
      'seen': 'seen-v2',
      'theirs': ['lib/a.dart'],
    });
    expect(find.text('已采用处理方式：逐个文件选择。'), findsOneWidget);
    expect(find.text('采用「mac-studio」版本的文件（1 项）'), findsOneWidget);
  });

  testWidgets('A5 中轉唯讀模式（writable=false）隱藏處理按鈕並顯示只讀說明', (tester) async {
    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [
              _shareJson(id: 's1', name: 'tap-code-docs', path: '/srv/docs', state: 'blocked', blockedTx: 'tx-ro'),
            ],
            'writable': false,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/shares/s1/transactions/tx-ro') {
          return _txJson(id: 'tx-ro', shareId: 's1', writable: false);
        }
        return null;
      },
    );

    expect(find.text('查看冲突'), findsOneWidget);
    await _tapScroll(tester, find.text('查看冲突'));
    expect(find.text('仅直接连接该执行内核时可处理写回冲突，当前为只读查看。'), findsOneWidget);
    expect(find.text('确认处理并恢复同步'), findsNothing);
  });

  for (final (conflict, desktop) in [(true, false), (true, true), (false, false)]) {
    final where = desktop ? '電腦' : '手機';
    testWidgets(conflict ? '點停止寫回的通知（$where）：直接到處理頁，返回後留在共享詳情' : '會話浮層的「共享详情」：停在詳情，不自動打開處理頁', (tester) async {
      await _openPool(
        tester,
        desktop: desktop,
        poolShare: (id: 's1', name: '', conflict: conflict),
        handler: (method, path, body) => switch ((method, path)) {
          ('GET', '/pool/shares') => {
            'shares': [
              _shareJson(id: 's1', name: 'tap-code-docs', path: '/srv/docs', state: 'blocked', blockedTx: 'tx-c1'),
            ],
            'writable': true,
          },
          ('GET', '/pool/shares/s1') => {
            ..._shareJson(id: 's1', name: 'tap-code-docs', path: '/srv/docs', state: 'blocked', blockedTx: 'tx-c1'),
            'transactions': <Object>[],
            'writable': true,
          },
          ('GET', '/pool/peers') => {
            'peers': [_peerJson()],
          },
          ('GET', '/pool/shares/s1/transactions/tx-c1') => _txJson(
            id: 'tx-c1',
            shareId: 's1',
            state: 'recovery_required',
            seen: 'seen-v1',
            artifacts: true,
          ),
          _ => null,
        },
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 300));
      }
      if (!desktop) expect(find.byType(PoolShareDetailPage, skipOffstage: false), findsOneWidget);
      expect(find.byType(PoolConflictPage), conflict ? findsOneWidget : findsNothing);
      if (!conflict) return;
      // 返回：留在詳情，不會再彈一次。
      closeLevel(tester.element(find.byType(PoolConflictPage)));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 300));
      }
      expect(find.byType(PoolConflictPage, skipOffstage: false), findsNothing);
      expect(find.byType(PoolShareDetailPage), findsOneWidget);
    });
  }

  Map<String, Object?> replicaJson({
    required String id,
    required String serverId,
    required String folderId,
    required String name,
    String serverName = 'dev-linux',
    String state = 'ready',
    int epoch = 1,
    int? clonedAt,
    int? checkedAt,
    String? branch = 'main',
    String? head = '1111111222222222333333344444444555555555',
    String? remoteHead = '1111111222222222333333344444444555555555',
    bool hasUpdate = false,
    bool needsConfirmation = false,
    String? error,
    Map<String, Object?>? latestPush,
  }) => {
    'id': id,
    'serverId': serverId,
    'folderId': folderId,
    'name': name,
    'path': '/data/pool/replicas/$id',
    'state': state,
    'epoch': epoch,
    'createdAt': testNow - 600000,
    'clonedAt': clonedAt,
    'checkedAt': checkedAt ?? testNow - 120000,
    'serverName': serverName,
    'sourceEpoch': epoch,
    'remoteHead': remoteHead,
    'branch': branch,
    'head': head,
    'hasUpdate': hasUpdate,
    'error': error,
    'needsConfirmation': needsConfirmation,
    'latestPush': latestPush,
  };

  testWidgets('B1 来自其他执行内核：分组五种状态、添加与取得副本、移除保留本地文件、无新建会话与 pool 事件重读', (tester) async {
    var replicasCalls = 0;
    final addedPayloads = <Map<String, Object?>>[];
    final clonedIds = <String>[];
    final removedIds = <String>[];

    var replicas = <Map<String, Object?>>[
      replicaJson(
        id: 'r-ready',
        serverId: 'srv-a',
        folderId: 'f-ready',
        name: 'api-core',
        state: 'ready',
        clonedAt: testNow - 300000,
        hasUpdate: true,
        latestPush: {
          'stream': 'st-1',
          'replicaId': 'r-ready',
          'state': 'synced',
          'message': '已写回「dev-linux」的目录',
          'createdAt': testNow - 180000,
          'updatedAt': testNow - 120000,
          'commit': 'abcdef1234567890abcdef1234567890abcdef12',
          'items': 2,
        },
      ),
      replicaJson(
        id: 'r-not-cloned',
        serverId: 'srv-a',
        folderId: 'f-pending',
        name: 'sdk-lib',
        state: 'not_cloned',
        clonedAt: null,
        branch: null,
        head: null,
      ),
      replicaJson(
        id: 'r-blocked',
        serverId: 'srv-a',
        folderId: 'f-blocked',
        name: 'tap-code-docs',
        state: 'blocked',
        clonedAt: testNow - 240000,
      ),
      replicaJson(
        id: 'r-revoked',
        serverId: 'srv-a',
        folderId: 'f-revoked',
        name: 'old-notes',
        state: 'revoked',
        clonedAt: testNow - 400000,
      ),
      replicaJson(
        id: 'r-offline',
        serverId: 'srv-b',
        folderId: 'f-off',
        name: 'ios-app',
        serverName: 'mac-mini',
        state: 'disconnected',
        clonedAt: testNow - 500000,
      ),
    ];

    final availableA = <Map<String, Object?>>[
      {'id': 'f-ready', 'name': 'api-core', 'state': 'active', 'epoch': 1},
      {'id': 'f-pending', 'name': 'sdk-lib', 'state': 'active', 'epoch': 1},
      {'id': 'f-blocked', 'name': 'tap-code-docs', 'state': 'blocked', 'epoch': 1},
      {'id': 'f-unadded', 'name': 'new-shared', 'state': 'active', 'epoch': 1},
    ];

    final opened = await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {'shares': <Object>[], 'writable': true};
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {'peers': <Object>[]};
        }
        if (method == 'GET' && path == '/pool/replicas') {
          replicasCalls++;
          return {
            'replicas': replicas,
            'servers': [
              {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
              {'id': 'srv-b', 'name': 'mac-mini', 'connected': false, 'paired': true},
            ],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/servers/srv-a/available') {
          return {'shares': availableA};
        }
        if (method == 'POST' && path == '/pool/replicas') {
          final map = (body as Map).cast<String, Object?>();
          addedPayloads.add(map);
          final created = replicaJson(
            id: 'r-new',
            serverId: map['serverId'] as String,
            folderId: map['folderId'] as String,
            name: 'new-shared',
            state: 'not_cloned',
            clonedAt: null,
          );
          replicas = [...replicas, created];
          return created;
        }
        if (method == 'POST' && path == '/pool/replicas/r-not-cloned/clone') {
          clonedIds.add('r-not-cloned');
          replicas = [
            for (final r in replicas)
              if (r['id'] == 'r-not-cloned')
                replicaJson(
                  id: 'r-not-cloned',
                  serverId: 'srv-a',
                  folderId: 'f-pending',
                  name: 'sdk-lib',
                  state: 'ready',
                  clonedAt: testNow,
                )
              else
                r,
          ];
          return replicas.firstWhere((r) => r['id'] == 'r-not-cloned');
        }
        if (method == 'DELETE' && path == '/pool/replicas/r-revoked') {
          removedIds.add('r-revoked');
          replicas = [
            for (final r in replicas)
              if (r['id'] != 'r-revoked') r,
          ];
          return <String, Object?>{};
        }
        return null;
      },
    );

    expect(find.text('来自 dev-linux'), findsOneWidget);
    expect(find.text('来自 mac-mini'), findsOneWidget);
    // 五種狀態齊全，且不放「新建会话」按鈕
    expect(find.text('尚未取得'), findsAtLeastNWidgets(2));
    expect(find.text('已取得'), findsOneWidget);
    expect(find.text('已写回'), findsOneWidget);
    expect(find.text('有新版本'), findsOneWidget);
    expect(find.text('「dev-linux」有待处理的冲突'), findsOneWidget);
    expect(find.text('连接已断开'), findsAtLeastNWidgets(2));
    expect(find.text('已撤销访问'), findsOneWidget);
    expect(find.text('新建会话'), findsNothing);

    // 點擊未添加共享的「添加」→ POST /pool/replicas
    await _tapScroll(tester, find.text('添加'));
    expect(addedPayloads, [
      {'serverId': 'srv-a', 'folderId': 'f-unadded'},
    ]);

    // 點擊未取得副本的「取得本地副本」→ POST /pool/replicas/r-not-cloned/clone
    await _tapScroll(tester, find.text('取得本地副本').first);
    expect(clonedIds, ['r-not-cloned']);

    // 點擊已撤銷項目的「移除条目（保留本地文件）」→ 確認框寫明不刪本地目錄 → 0.6s 危險冷卻後移除
    await _tapScroll(tester, find.text('移除条目（保留本地文件）'));
    expect(find.textContaining('不会删除本地副本目录中的文件'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 650));
    await _tapScroll(tester, find.text('确认移除条目'));
    expect(removedIds, ['r-revoked']);
    expect(find.text('old-notes'), findsNothing);

    // 收到 {type: "pool", replicaId: ...} 事件應自動重讀副本清單
    final beforeCalls = replicasCalls;
    opened.workspace.poolSpace.emit({'type': 'pool', 'replicaId': 'r-ready', 'state': 'ready'});
    await tester.pump(const Duration(milliseconds: 150));
    expect(replicasCalls, greaterThan(beforeCalls));
  });

  testWidgets('B1 同一台來源登記兩次（自己添加的伺服器與它連回來的通道）：合成一組，已有副本的共享不再列「添加」', (tester) async {
    final added = <Object?>[];
    var ownFails = false;
    final opened = await _openPool(
      tester,
      handler: (method, path, body) => switch ((method, path)) {
        ('GET', '/pool/shares') => {'shares': <Object>[], 'writable': true},
        ('GET', '/pool/peers') => {'peers': <Object>[]},
        ('GET', '/pool/replicas') => {
          'replicas': [
            replicaJson(
              id: 'r-1',
              serverId: 'backend-a',
              folderId: 'f-1',
              name: 'api-core',
              serverName: 'laptop',
              clonedAt: testNow - 300000,
            ),
          ],
          'servers': [
            {'id': 'backend-a', 'name': 'laptop', 'backendId': 'backend-a', 'connected': true, 'paired': true},
            {'id': 'srv-a', 'name': '我的笔记本', 'backendId': 'backend-a', 'connected': true, 'paired': true},
          ],
          'writable': true,
        },
        ('GET', '/pool/servers/srv-a/available') when ownFails => throw const ApiError('连接超时', 504, {
          'code': 'server_unreachable',
        }),
        ('GET', '/pool/servers/backend-a/available' || '/pool/servers/srv-a/available') => {
          'shares': [
            {'id': 'f-1', 'name': 'api-core', 'state': 'active', 'epoch': 1},
            {'id': 'f-2', 'name': 'sdk-lib', 'state': 'active', 'epoch': 1},
          ],
        },
        ('POST', '/pool/replicas') => () {
          added.add(body);
          return replicaJson(id: 'r-2', serverId: 'srv-a', folderId: 'f-2', name: 'sdk-lib', state: 'not_cloned');
        }(),
        _ => null,
      },
    );
    // 一組，名稱用自己添加時取的；同一份共享只列一次。
    expect(find.text('来自 我的笔记本'), findsOneWidget);
    expect(find.text('来自 laptop'), findsNothing);
    expect(find.text('来自其他执行内核（2）'), findsOneWidget);
    expect(find.text('api-core'), findsOneWidget);
    expect(find.text('已取得'), findsOneWidget);
    expect(find.text('sdk-lib'), findsOneWidget);
    expect(find.text('添加'), findsOneWidget);
    // 本機還沒有共享：副本排在前面；進詳情只有整列一個入口。
    expect(tester.getTopLeft(find.text('来自其他执行内核（2）')).dy, lessThan(tester.getTopLeft(find.text('尚未共享任何文件夹')).dy));
    expect(find.text('同步状态'), findsNothing);
    await _tapScroll(tester, find.text('添加'));
    expect(added, hasLength(1));

    // 其中一筆連不上：另一筆查得到，不算離線，也不顯示查詢失敗。
    ownFails = true;
    opened.workspace.poolSpace.emit({'type': 'pool', 'replicaId': 'r-1'});
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已连接'), findsOneWidget);
    expect(find.textContaining('无法查询远端共享列表'), findsNothing);
  });

  testWidgets('B2 副本详情：恢复关联确认（confirm:true）、检查拉取与错误透传、重新查询写回结果（recheck=1）与推送记录', (tester) async {
    var needsConfirm = true;
    final fetchBodies = <Map<String, Object?>>[];
    var recheckCalled = false;
    var pushState = 'unknown';
    var failSecondFetch = false;

    await _openPool(
      tester,
      desktop: false,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {'shares': <Object>[], 'writable': true};
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {'peers': <Object>[]};
        }
        if (method == 'GET' && path == '/pool/replicas') {
          return {
            'replicas': [
              replicaJson(
                id: 'r-1',
                serverId: 'srv-a',
                folderId: 'f-1',
                name: 'api-core',
                state: 'ready',
                clonedAt: testNow - 300000,
                hasUpdate: true,
                needsConfirmation: needsConfirm,
                latestPush: {
                  'stream': 'st-1',
                  'replicaId': 'r-1',
                  'state': pushState,
                  'message': pushState == 'synced' ? '已写回「dev-linux」的目录' : '结果待确认',
                  'createdAt': testNow - 180000,
                  'updatedAt': testNow - 120000,
                  'commit': 'abcdef1234567890abcdef1234567890abcdef12',
                  'items': 3,
                },
              ),
            ],
            'servers': [
              {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
            ],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/servers/srv-a/available') {
          return {
            'shares': [
              {'id': 'f-1', 'name': 'api-core', 'state': 'active', 'epoch': 1},
            ],
          };
        }
        if (method == 'GET' && path == '/pool/replicas/r-1/pushes') {
          return {
            'pushes': [
              {
                'stream': 'st-1',
                'replicaId': 'r-1',
                'state': pushState,
                'message': pushState == 'synced' ? '已写回「dev-linux」的目录' : '结果待确认',
                'createdAt': testNow - 180000,
                'updatedAt': testNow - 120000,
                'commit': 'abcdef1234567890abcdef1234567890abcdef12',
                'items': 3,
              },
            ],
          };
        }
        if (method == 'GET' && path == '/pool/replicas/r-1/pushes?recheck=1') {
          recheckCalled = true;
          pushState = 'synced';
          return {
            'pushes': [
              {
                'stream': 'st-1',
                'replicaId': 'r-1',
                'state': 'synced',
                'message': '已写回「dev-linux」的目录',
                'createdAt': testNow - 180000,
                'updatedAt': testNow - 60000,
                'commit': 'abcdef1234567890abcdef1234567890abcdef12',
                'items': 3,
              },
            ],
          };
        }
        if (method == 'POST' && path == '/pool/replicas/r-1/fetch') {
          final map = (body as Map).cast<String, Object?>();
          fetchBodies.add(map);
          if (map['confirm'] == true) {
            needsConfirm = false;
            return replicaJson(
              id: 'r-1',
              serverId: 'srv-a',
              folderId: 'f-1',
              name: 'api-core',
              state: 'ready',
              clonedAt: testNow - 300000,
              hasUpdate: true,
              needsConfirmation: false,
            );
          }
          if (failSecondFetch) {
            throw const ApiError('本地工作区存在未提交改动，请先处理后再拉取', 409, {'code': 'git_failed'});
          }
          failSecondFetch = true;
          return replicaJson(
            id: 'r-1',
            serverId: 'srv-a',
            folderId: 'f-1',
            name: 'api-core',
            state: 'ready',
            clonedAt: testNow - 300000,
            hasUpdate: false,
            needsConfirmation: false,
          );
        }
        return null;
      },
    );

    // 進入 B2 詳情頁
    await _tapScroll(tester, find.text('api-core').first);
    expect(find.text('来源执行内核已重新连接'), findsOneWidget);
    await _tapScroll(tester, find.text('详细信息'));
    expect(
      find.descendant(of: find.byType(PoolReplicaDetailPage), matching: find.text('/data/pool/replicas/r-1')),
      findsOneWidget,
    );
    expect(find.text('main · 1111111'), findsOneWidget);
    expect(find.text('结果待确认'), findsAtLeastNWidgets(1));
    expect(find.bySemanticsLabel('重新查询提交 abcdef1 的写回结果'), findsOneWidget);

    // 點擊「确认恢复关联」→ POST /fetch 帶 {confirm: true}
    await _tapScroll(tester, find.text('确认恢复关联'));
    expect(fetchBodies, [
      {'confirm': true},
    ]);
    expect(find.text('来源执行内核已重新连接'), findsNothing);

    // 點擊「重新查询写回结果」→ GET /pushes?recheck=1（絕不重推）
    await _tapScroll(tester, find.text('重新查询写回结果'));
    expect(recheckCalled, isTrue);
    expect(find.text('已写回'), findsAtLeastNWidgets(1));
    // 查到結果之後就沒有待確認的推送，不再給這個按鈕。
    expect(find.text('重新查询写回结果'), findsNothing);

    // 點擊「检查更新」→ 先成功，再驗證錯誤透傳不覆蓋
    await _tapScroll(tester, find.text('检查更新'));
    expect(fetchBodies.length, 2);
    await _tapScroll(tester, find.text('检查更新'));
    expect(find.text('本地工作区存在未提交改动，请先处理后再拉取'), findsOneWidget);
  });

  testWidgets('B1／B2 中转只读模式（writable=false）隐藏写入按钮并显示只读提示', (tester) async {
    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {'shares': <Object>[], 'writable': false};
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {'peers': <Object>[]};
        }
        if (method == 'GET' && path == '/pool/replicas') {
          return {
            'replicas': [
              replicaJson(
                id: 'r-ro',
                serverId: 'srv-a',
                folderId: 'f-1',
                name: 'api-core',
                state: 'ready',
                clonedAt: testNow - 200000,
                needsConfirmation: true,
              ),
            ],
            'servers': [
              {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
            ],
            'writable': false,
          };
        }
        if (method == 'GET' && path == '/pool/servers/srv-a/available') {
          return {
            'shares': [
              {'id': 'f-1', 'name': 'api-core', 'state': 'active', 'epoch': 1},
              {'id': 'f-2', 'name': 'unadded-dir', 'state': 'active', 'epoch': 1},
            ],
          };
        }
        if (method == 'GET' && path == '/pool/replicas/r-ro/pushes') {
          return {'pushes': <Object>[]};
        }
        return null;
      },
    );

    // B1 隱藏「添加」與「取得本地副本」
    expect(find.text('unadded-dir'), findsOneWidget);
    expect(find.text('添加'), findsNothing);
    expect(find.text('取得本地副本'), findsNothing);
    // 進入 B2 隱藏「确认恢复关联」「检查更新」「移除条目（保留本地文件）」
    await _tapScroll(tester, find.text('api-core').first);
    expect(find.text('取得本地副本、检查拉取、恢复关联与移除条目请直接连接该执行内核，当前为只读查看。'), findsOneWidget);
    expect(find.text('确认恢复关联'), findsNothing);
    expect(find.text('检查更新'), findsNothing);
    expect(find.text('移除条目（保留本地文件）'), findsNothing);
  });

  testWidgets('B1 新建会话按钮：带共享副本回调并附规范读屏标签', (tester) async {
    PoolReplica? started;
    await _openPool(
      tester,
      onNewReplicaSession: (replica) => started = replica,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') return {'shares': <Object>[], 'writable': true};
        if (method == 'GET' && path == '/pool/peers') return {'peers': <Object>[]};
        if (method == 'GET' && path == '/pool/replicas') {
          return {
            'replicas': [
              replicaJson(
                id: 'r-ready',
                serverId: 'srv-a',
                folderId: 'f-1',
                name: 'api-core',
                state: 'ready',
                clonedAt: testNow - 100000,
              ),
              replicaJson(
                id: 'r-offline-cloned',
                serverId: 'srv-b',
                folderId: 'f-2',
                name: 'ios-app',
                serverName: 'mac-mini',
                state: 'disconnected',
                clonedAt: testNow - 200000,
              ),
            ],
            'servers': [
              {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
              {'id': 'srv-b', 'name': 'mac-mini', 'connected': false, 'paired': true},
            ],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/servers/srv-a/available') {
          return {
            'shares': [
              {'id': 'f-1', 'name': 'api-core', 'state': 'active', 'epoch': 1},
            ],
          };
        }
        return null;
      },
    );

    expect(find.bySemanticsLabel('在来自 dev-linux 的共享文件夹 api-core 中新建会话'), findsOneWidget);
    expect(find.text('继续本地会话'), findsOneWidget);
    await _tapScroll(tester, find.bySemanticsLabel('在来自 dev-linux 的共享文件夹 api-core 中新建会话'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(started?.id, 'r-ready');
  });

  testWidgets('A2 共享向導：按 .gitignore 排除預設開啟，預覽分開顯示數量與示例路徑，可關閉', (tester) async {
    final previewCalls = <Map<String, Object?>>[];
    Map<String, Object?>? createdBody;

    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {'shares': <Object?>[], 'writable': true};
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'POST' && path == '/pool/shares/preview') {
          final map = (body! as Map).cast<String, Object?>();
          previewCalls.add(map);
          final useGi = map['useGitignore'] == true;
          return {
            'files': useGi ? 4 : 10,
            'bytes': 2048,
            'excluded': 2,
            'gitignoreExcluded': useGi ? 6 : 0,
            'gitignoreExcludedSamples': useGi
                ? ['cache/', 'drop.tmp', 'sub/a.bak', 'sub/b.bak', 'sub/c.bak', 'sub/d.bak']
                : <String>[],
            'tooLarge': 0,
            'unsupported': 0,
            'entries': [
              {'path': '.gitignore', 'kind': 'file', 'bytes': 48, 'executable': false},
              {'path': 'README.md', 'kind': 'file', 'bytes': 512, 'executable': false},
            ],
          };
        }
        if (method == 'POST' && path == '/pool/shares') {
          createdBody = (body! as Map).cast<String, Object?>();
          return _shareJson(
            id: 's-gi',
            name: 'gi-proj',
            path: '/srv/gi-proj',
            useGitignore: createdBody!['useGitignore'] == true,
          );
        }
        if (method == 'GET' && path == '/pool/shares/s-gi') {
          return {
            ..._shareJson(
              id: 's-gi',
              name: 'gi-proj',
              path: '/srv/gi-proj',
              useGitignore: createdBody?['useGitignore'] == true,
            ),
            'transactions': <Object?>[],
            'writable': true,
          };
        }
        if (method == 'GET' && path.startsWith('/pool/shares/s-gi/transactions')) {
          return {'transactions': <Object?>[], 'nextBefore': null};
        }
        return null;
      },
    );

    await _tapScroll(tester, find.text('共享本地文件夹'));
    expect(find.text('按 .gitignore 排除'), findsOneWidget);
    expect(find.text('读取文件夹中各层的 .gitignore 与 .git/info/exclude，规则更改后在下次同步时生效。'), findsOneWidget);

    await tester.enterText(find.bySemanticsLabel('本机文件夹路径'), '/srv/gi-proj');
    await tester.pump();
    await _tapScroll(tester, find.text('下一步：预览共享内容'));

    expect(previewCalls, hasLength(1));
    expect(previewCalls.first['useGitignore'], isTrue);
    expect(find.textContaining('自定义规则排除 2 项'), findsOneWidget);
    expect(find.textContaining('按 .gitignore 排除 6 项'), findsOneWidget);
    expect(
      find.textContaining('cache/ · drop.tmp · sub/a.bak · sub/b.bak · sub/c.bak 等 6 项', findRichText: true),
      findsOneWidget,
    );

    // 返回上一步關閉開關再預覽與建立
    await _tapScroll(tester, find.text('上一步'));
    await _tapScroll(tester, find.text('按 .gitignore 排除'));
    await _tapScroll(tester, find.text('下一步：预览共享内容'));
    expect(previewCalls, hasLength(2));
    expect(previewCalls.last['useGitignore'], isFalse);
    expect(find.textContaining('按 .gitignore 排除'), findsNothing);
    expect(find.textContaining('已排除 2 项'), findsOneWidget);

    await _tapScroll(tester, find.text('我已了解对方可读取共享后的可达历史，且新增排除规则无法撤回历史内容'));
    await _tapScroll(tester, find.text('下一步：选择执行内核'));
    await _tapScroll(tester, find.text('开启共享'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(createdBody?['useGitignore'], isFalse);
  });

  testWidgets('A3 共享詳情：已有共享開啟按 .gitignore 排除須確認，關閉直接生效', (tester) async {
    var share = _shareJson(id: 's1', name: 'legacy-proj', path: '/srv/legacy', useGitignore: false);
    final patchBodies = <Map<String, Object?>>[];

    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [share],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/shares/s1') {
          return {...share, 'transactions': <Object?>[], 'writable': true};
        }
        if (method == 'GET' && path.startsWith('/pool/shares/s1/transactions')) {
          return {'transactions': <Object?>[], 'nextBefore': null};
        }
        if (method == 'PATCH' && path == '/pool/shares/s1') {
          final map = (body! as Map).cast<String, Object?>();
          patchBodies.add(map);
          if (map.containsKey('useGitignore')) {
            share = {...share, 'useGitignore': map['useGitignore'] == true};
          }
          if (map.containsKey('excludes')) {
            share = {...share, 'excludes': map['excludes']};
          }
          return share;
        }
        return null;
      },
    );

    await _tapScroll(tester, find.text('legacy-proj'));
    expect(find.text('按 .gitignore 排除'), findsOneWidget);

    // 點擊開關（從關到開）：先顯示確認提示，不直接送 PATCH。
    await _tapScroll(tester, find.text('按 .gitignore 排除'));
    expect(patchBodies, isEmpty);
    expect(find.textContaining('对方副本中新被排除的文件将在下次拉取时移除'), findsOneWidget);
    expect(find.text('确认开启'), findsOneWidget);

    // 按確認開啟後才送出 PATCH {useGitignore: true}。
    await _tapScroll(tester, find.text('确认开启'));
    expect(patchBodies, hasLength(1));
    expect(patchBodies.last['useGitignore'], isTrue);
    expect(find.textContaining('已开启按 .gitignore 排除'), findsOneWidget);

    // 再次點擊開關（從開到關）：直接送出 PATCH {useGitignore: false}。
    await _tapScroll(tester, find.text('按 .gitignore 排除'));
    expect(patchBodies, hasLength(2));
    expect(patchBodies.last['useGitignore'], isFalse);

    // 進入「编辑排除规则」子頁開啟開關：點擊保存同樣須先確認。
    await _tapScroll(tester, find.text('编辑排除规则'));
    await _tapScroll(tester, find.text('按 .gitignore 排除'));
    await _tapScroll(tester, find.text('保存排除规则'));
    expect(patchBodies, hasLength(2));
    expect(find.text('确认开启并保存'), findsOneWidget);
    await _tapScroll(tester, find.text('确认开启并保存'));
    expect(patchBodies, hasLength(3));
    expect(patchBodies.last['useGitignore'], isTrue);
  });

  testWidgets('A2 步驟 3 預設由本機主動外連遠端執行內核：訪問令牌直連與配對碼核對後自動勾選並建立共享', (tester) async {
    var peers = <Map<String, Object?>>[];
    Map<String, Object?>? postServerBody;
    Map<String, Object?>? createShareBody;
    var pairApproved = false;
    final opened = await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') return {'shares': <Object?>[], 'writable': true};
        if (method == 'GET' && path == '/pool/peers') return {'peers': peers};
        if (method == 'POST' && path == '/pool/shares/preview') return _onePreview;
        if (method == 'POST' && path == '/servers') {
          postServerBody = (body! as Map).cast<String, Object?>();
          if (postServerBody!.containsKey('code')) {
            return {
              'id': 'srv-pair',
              'name': 'hk-pair',
              'url': postServerBody!['url'],
              'state': 'connecting',
              'pairing': {'check': '7391', 'by': 'hk-pair', 'expiresAt': testNow + 300000},
            };
          }
          peers = [
            {
              ..._peerJson(backendId: 'backend-b1', name: 'build-01'),
              'serverId': 'srv-b1',
              'reverseCapable': true,
              'connected': true,
            },
          ];
          return {
            'id': 'srv-b1',
            'name': 'build-01',
            'url': postServerBody!['url'],
            'backendId': 'backend-b1',
            'state': 'online',
            'kernelPool': true,
            'kernelPoolReverse': true,
          };
        }
        if (method == 'GET' && path == '/servers/srv-pair') {
          if (!pairApproved) {
            return {
              'id': 'srv-pair',
              'name': 'hk-pair',
              'url': 'https://hk.example.com',
              'state': 'connecting',
              'pairing': {'check': '7391', 'by': 'hk-pair', 'expiresAt': testNow + 300000},
            };
          }
          peers = [
            ...peers,
            {
              ..._peerJson(backendId: 'backend-hk', name: 'hk-pair'),
              'serverId': 'srv-pair',
              'reverseCapable': true,
              'connected': true,
            },
          ];
          return {
            'id': 'srv-pair',
            'name': 'hk-pair',
            'url': 'https://hk.example.com',
            'backendId': 'backend-hk',
            'state': 'online',
            'kernelPool': true,
            'kernelPoolReverse': true,
          };
        }
        if (method == 'POST' && path == '/pool/shares') {
          createShareBody = (body! as Map).cast<String, Object?>();
          return _shareJson(
            id: 's-created',
            name: createShareBody!['name'] as String,
            path: createShareBody!['path'] as String,
            peers: (createShareBody!['peers'] as List).cast<String>(),
          );
        }
        if (method == 'GET' && path == '/pool/shares/s-created') {
          return {
            ..._shareJson(
              id: 's-created',
              name: 'my-proj',
              path: '/srv/my-proj',
              peers: const ['backend-b1', 'backend-hk'],
            ),
            'transactions': <Object?>[],
            'writable': true,
          };
        }
        if (method == 'GET' && path.startsWith('/pool/shares/s-created/transactions')) {
          return {'transactions': <Object?>[], 'nextBefore': null};
        }
        return null;
      },
    );
    await _wizardToStep3(tester);

    // 預設顯示本機主動外連遠端內核表單，不露出被動「本机网址／生成配对码／新建访问凭据」。
    expect(find.text('尚未连接远程执行内核'), findsOneWidget);
    expect(find.textContaining('也无需在远程内核添加本机'), findsOneWidget);
    expect(find.text('连接远程内核'), findsOneWidget);
    expect(find.text('本机网址'), findsNothing);
    expect(find.text('生成配对码'), findsNothing);
    expect(find.text('新建访问凭据'), findsNothing);

    // 1. 使用遠端訪問令牌外連：完成後自動重讀 /pool/peers 並自動勾選為授權對象。
    await tester.enterText(find.bySemanticsLabel('远程内核网址'), 'https://bero.example.com');
    await tester.enterText(find.bySemanticsLabel('访问令牌'), 'tap_remote_secret_123');
    await tester.pump();
    await _tapScroll(tester, find.text('连接远程内核'));
    expect(postServerBody, {'url': 'https://bero.example.com', 'token': 'tap_remote_secret_123'});
    expect(find.text('已连接「build-01」，已自动勾选为授权对象。'), findsOneWidget);
    expect(find.textContaining('本机主动连接 · 反向同步通道'), findsOneWidget);

    // 2. 再切換到「8 位配对码」外連第二台遠端內核，核對 4 位數字完成後同樣自動勾選。
    await _tapScroll(tester, find.text('8 位配对码'));
    await tester.enterText(find.bySemanticsLabel('远程内核网址'), 'https://hk.example.com');
    await tester.enterText(find.bySemanticsLabel('配对码'), 'ABCD-2345');
    await tester.pump();
    await _tapScroll(tester, find.text('连接远程内核'));
    expect(postServerBody, {'url': 'https://hk.example.com', 'code': 'ABCD2345'});
    expect(find.text('7391'), findsOneWidget);
    expect(find.text('等待远程内核确认…'), findsOneWidget);

    pairApproved = true;
    await tester.pump(const Duration(milliseconds: 1600));
    await tester.pump();
    expect(find.text('已连接「hk-pair」，已自动勾选为授权对象。'), findsOneWidget);
    expect(opened.api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/servers'), hasLength(2));

    // 點擊「开启共享」：兩台新外連的遠端內核都已自動帶入 peers。
    await _tapScroll(tester, find.text('开启共享'));
    expect(createShareBody, isNotNull);
    expect(createShareBody!['peers'], containsAll(['backend-b1', 'backend-hk']));
  });

  testWidgets('A3 添加执行内核：預設由本機主動外連遠端內核，連接成功後即可一鍵授權', (tester) async {
    var share = _shareJson(id: 's1', name: 'api-core', path: '/srv/api-core', peers: const ['peer-b']);
    var peers = [_peerJson()];
    Map<String, Object?>? postServerBody;
    Map<String, Object?>? patchBody;
    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [share],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') return {'peers': peers};
        if (method == 'GET' && path == '/pool/shares/s1') {
          return {...share, 'transactions': <Object?>[], 'writable': true};
        }
        if (method == 'GET' && path.startsWith('/pool/shares/s1/transactions')) {
          return {'transactions': <Object?>[], 'nextBefore': null};
        }
        if (method == 'POST' && path == '/servers') {
          postServerBody = (body! as Map).cast<String, Object?>();
          peers = [
            ...peers,
            {
              ..._peerJson(backendId: 'peer-out', name: 'remote-gpu'),
              'serverId': 'srv-gpu',
              'reverseCapable': true,
              'connected': true,
            },
          ];
          return {
            'id': 'srv-gpu',
            'name': 'remote-gpu',
            'url': postServerBody!['url'],
            'backendId': 'peer-out',
            'state': 'online',
            'kernelPool': true,
            'kernelPoolReverse': true,
          };
        }
        if (method == 'PATCH' && path == '/pool/shares/s1') {
          patchBody = (body! as Map).cast<String, Object?>();
          share = {...share, 'peers': patchBody!['peers']};
          return share;
        }
        return null;
      },
    );

    await _tapScroll(tester, find.text('api-core'));
    expect(find.bySemanticsLabel(RegExp('^添加执行内核，本机主动连接远程内核')), findsOneWidget);
    await _tapScroll(tester, find.text('添加执行内核'));

    // 預設是本機主動外連遠端內核，不露出本機網址與被動配對碼。
    expect(find.text('连接新的远程执行内核'), findsOneWidget);
    expect(find.text('本机网址'), findsNothing);
    expect(find.text('生成配对码'), findsNothing);

    await tester.enterText(find.bySemanticsLabel('远程内核网址'), 'https://gpu.example.com');
    await tester.enterText(find.bySemanticsLabel('访问令牌'), 'tap_gpu_tok');
    await tester.pump();
    await _tapScroll(tester, find.text('连接远程内核'));
    expect(postServerBody, {'url': 'https://gpu.example.com', 'token': 'tap_gpu_tok'});
    expect(find.text('remote-gpu'), findsOneWidget);
    expect(find.text('反向通道'), findsOneWidget);

    await _tapScroll(tester, find.text('授权'));
    expect(patchBody!['peers'], ['peer-b', 'peer-out']);
    expect(find.text('已授权「remote-gpu」访问此共享文件夹'), findsOneWidget);
  });

  testWidgets('A2 步驟 3 兼容旧版折叠区：展開後可生成配对码、核對允許後自動重讀，新對象出現後停止重讀', (tester) async {
    var peers = <Map<String, Object?>>[];
    var claimed = false;
    Map<String, Object?>? approveBody;
    final opened = await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') return {'shares': <Object?>[], 'writable': true};
        if (method == 'GET' && path == '/pool/peers') return {'peers': peers};
        if (method == 'POST' && path == '/pool/shares/preview') return _onePreview;
        if (method == 'POST' && path == '/pairings') {
          return {
            'id': 'p1',
            'code': '0123456789abcdef0123456789abcdef',
            'short': 'ABCD2345',
            'expiresAt': testNow + 300000,
          };
        }
        if (method == 'GET' && path == '/pairings/p1') {
          return claimed
              ? {
                  'state': 'claimed',
                  'claim': {'name': 'mac-studio 上的 Tap-Code', 'check': '4821'},
                }
              : {'state': 'waiting'};
        }
        if (method == 'POST' && path == '/pairings/p1/approve') {
          approveBody = (body! as Map).cast<String, Object?>();
          return {'name': approveBody!['name'], 'expiresAt': null};
        }
        return null;
      },
    );
    await _wizardToStep3(tester);

    // 預設為主動外連，舊版被動連接摺疊收起；展開「兼容旧版：由对方内核主动连接本机」後才顯示本機網址與兩個舊入口。
    expect(find.text('尚未连接远程执行内核'), findsOneWidget);
    expect(find.text('生成配对码'), findsNothing);
    expect(find.text('新建访问凭据'), findsNothing);
    await _tapScroll(tester, find.text('兼容旧版：由对方内核主动连接本机'));
    expect(find.text('前往配对服务器'), findsNothing);
    expect(find.text('生成配对码'), findsOneWidget);
    expect(find.text('新建访问凭据'), findsOneWidget);
    expect(find.text('http://fake'), findsOneWidget);
    expect(find.textContaining('此网址仅限本机访问'), findsNothing);
    expect(find.textContaining('在另一台执行内核的「设置 → 访问与连接 → 服务器」中添加本机'), findsOneWidget);

    await _tapScroll(tester, find.text('生成配对码'));
    await tester.pump();
    expect(opened.api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/pairings'), hasLength(1));
    expect(find.text('ABCD-2345'), findsOneWidget);
    expect(find.bySemanticsLabel('本机的配对二维码'), findsOneWidget);
    expect(find.text('生成配对码'), findsNothing);

    // 對方認領：事件連線通知後讀到名稱與核對數字，核對後允許。
    claimed = true;
    opened.workspace.poolSpace.emit({'type': 'pairings'});
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('请求添加本机'), findsOneWidget);
    expect(find.textContaining('4821'), findsOneWidget);
    await _tapScroll(tester, find.text('数字一致，允许'));
    expect(approveBody, isNotNull);
    expect(approveBody!['name'], 'mac-studio 上的 Tap-Code');
    expect(find.text('已允许「mac-studio 上的 Tap-Code」连接本机。正在等待对方添加本机并完成登记…'), findsOneWidget);
    expect(find.text('生成配对码'), findsOneWidget);

    // 對方登記後下一次重讀就出現在清單裡，並寫明下一步；之後不再重讀。
    final before = opened.api.requests.where((r) => r.$2 == '/pool/peers').length;
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(opened.api.requests.where((r) => r.$2 == '/pool/peers').length, before + 1);
    expect(find.text('mac-studio'), findsNothing);
    peers = [_peerJson(backendId: 'peer-new', name: 'mac-studio', serverId: null, reverseCapable: false)];
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(find.text('「mac-studio」已登记，请在上方勾选。'), findsOneWidget);
    expect(find.text('mac-studio'), findsOneWidget);
    expect(find.textContaining('正在等待对方'), findsNothing);
    final after = opened.api.requests.where((r) => r.$2 == '/pool/peers').length;
    await tester.pump(const Duration(seconds: 9));
    expect(opened.api.requests.where((r) => r.$2 == '/pool/peers').length, after);

    // 新對象可以直接勾選。
    await _tapScroll(tester, find.text('mac-studio'));
    expect(find.text('mac-studio'), findsNWidgets(2));
  });

  testWidgets('A2 步驟 3：本機網址只有本機連得到（127.0.0.1）時提醒對方換一個位址', (tester) async {
    await _openPool(
      tester,
      address: 'http://127.0.0.1:3001',
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') return {'shares': <Object?>[], 'writable': true};
        if (method == 'GET' && path == '/pool/peers') return {'peers': <Object?>[]};
        if (method == 'POST' && path == '/pool/shares/preview') return _onePreview;
        return null;
      },
    );
    await _wizardToStep3(tester);

    expect(find.text('http://127.0.0.1:3001'), findsNothing);
    await _tapScroll(tester, find.text('兼容旧版：由对方内核主动连接本机'));
    expect(find.text('http://127.0.0.1:3001'), findsOneWidget);
    expect(find.text('此网址仅限本机访问。请填写对方能够访问的本机地址，例如局域网或 Tailscale 地址。'), findsOneWidget);
  });

  testWidgets('B1：只用訪問凭据添加（未配對）而已連接的伺服器也查詢，換不成裝置時顯示原因', (tester) async {
    final opened = await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') return {'shares': <Object?>[], 'writable': true};
        if (method == 'GET' && path == '/pool/peers') return {'peers': <Object?>[]};
        if (method == 'GET' && path == '/pool/replicas') {
          return {
            'replicas': <Object?>[],
            'servers': [
              {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
              {'id': 'srv-t', 'name': 'nas-a', 'connected': true, 'paired': false},
              {'id': 'srv-off', 'name': 'old-mac', 'connected': false, 'paired': false},
            ],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/servers/srv-a/available') {
          return {
            'shares': [
              {'id': 'f-1', 'name': 'api-core', 'state': 'active', 'epoch': 1},
            ],
          };
        }
        if (method == 'GET' && path == '/pool/servers/srv-t/available') {
          throw const ApiError('「nas-a」的版本过旧，无法自动完成配对；请升级「nas-a」，或在「设置 → 服务器」中用配对码重新添加后再使用共享文件夹', 403, {
            'code': 'device_required',
          });
        }
        return null;
      },
    );
    await tester.pump();

    final asked = opened.api.requests.where((r) => r.$1 == 'GET' && r.$2.endsWith('/available')).map((r) => r.$2);
    expect(asked, containsAll(['/pool/servers/srv-a/available', '/pool/servers/srv-t/available']));
    // 已斷開的照舊不問。
    expect(asked, isNot(contains('/pool/servers/srv-off/available')));
    expect(find.text('来自 nas-a'), findsOneWidget);
    expect(find.text('无法查询远端共享列表：「nas-a」的版本过旧，无法自动完成配对；请升级「nas-a」，或在「设置 → 服务器」中用配对码重新添加后再使用共享文件夹'), findsOneWidget);
    expect(find.text('api-core'), findsOneWidget);
  });

  testWidgets('A2 步驟 3 已有對象（手機）：列表末尾「添加其他执行内核」展開兩個入口，取消配對時關閉配對', (tester) async {
    final opened = await _openPool(
      tester,
      desktop: false,
      section: null,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') return {'shares': <Object?>[], 'writable': true};
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'POST' && path == '/pool/shares/preview') return _onePreview;
        if (method == 'POST' && path == '/pairings') {
          return {
            'id': 'p2',
            'code': '0123456789abcdef0123456789abcdef',
            'short': 'WXYZ6789',
            'expiresAt': testNow + 300000,
          };
        }
        if (method == 'GET' && path == '/pairings/p2') return {'state': 'waiting'};
        if (method == 'DELETE' && path == '/pairings/p2') return <String, Object?>{};
        return null;
      },
    );
    await _tapScroll(tester, find.text('共享文件夹'));
    await _wizardToStep3(tester);

    expect(find.text('mac-studio'), findsOneWidget);
    expect(find.text('生成配对码'), findsNothing);
    expect(find.text('连接新的远程执行内核'), findsOneWidget);
    await _tapScroll(tester, find.text('连接新的远程执行内核'));
    expect(find.text('连接远程内核'), findsOneWidget);
    expect(find.text('生成配对码'), findsNothing);
    await _tapScroll(tester, find.text('兼容旧版：由对方内核主动连接本机'));
    expect(find.text('生成配对码'), findsOneWidget);
    expect(find.text('新建访问凭据'), findsOneWidget);

    await _tapScroll(tester, find.text('生成配对码'));
    await tester.pump();
    expect(find.text('WXYZ-6789'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _tapScroll(tester, find.text('取消').last);
    expect(opened.api.requests.where((r) => r.$1 == 'DELETE' && r.$2 == '/pairings/p2'), hasLength(1));
    expect(find.text('生成配对码'), findsOneWidget);
  });

  testWidgets('A3 添加执行内核：沒有可追加時給兩個入口，新建访问凭据後重讀，逾時可刷新，新對象授權', (tester) async {
    var share = _shareJson(id: 's1', name: 'api-core', path: '/srv/api-core', peers: const ['peer-b']);
    var peers = [_peerJson()];
    Map<String, Object?>? tokenBody;
    Map<String, Object?>? patchBody;
    final opened = await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [share],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') return {'peers': peers};
        if (method == 'GET' && path == '/pool/shares/s1') {
          return {...share, 'transactions': <Object?>[], 'writable': true};
        }
        if (method == 'GET' && path.startsWith('/pool/shares/s1/transactions')) {
          return {'transactions': <Object?>[], 'nextBefore': null};
        }
        if (method == 'POST' && path == '/tokens') {
          tokenBody = (body! as Map).cast<String, Object?>();
          return {'token': 'tap_pool_secret', 'expiresAt': null};
        }
        if (method == 'PATCH' && path == '/pool/shares/s1') {
          patchBody = (body! as Map).cast<String, Object?>();
          share = {...share, 'peers': patchBody!['peers']};
          return share;
        }
        return null;
      },
    );
    await _tapScroll(tester, find.text('api-core'));
    expect(find.text('添加执行内核'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^添加执行内核，本机主动连接远程内核')), findsOneWidget);
    await _tapScroll(tester, find.text('添加执行内核'));
    expect(find.text('连接新的远程执行内核'), findsOneWidget);
    expect(find.text('生成配对码'), findsNothing);
    await _tapScroll(tester, find.text('兼容旧版：由对方内核主动连接本机'));
    expect(find.text('生成配对码'), findsOneWidget);
    expect(find.text('http://fake'), findsOneWidget);

    await _tapScroll(tester, find.text('新建访问凭据'));
    expect(find.text('共享文件夹'), findsWidgets);
    await _tapScroll(tester, find.text('新建访问凭据'));
    expect(tokenBody, {'label': '共享文件夹', 'validDays': null});
    expect(find.text('tap_pool_secret'), findsOneWidget);
    expect(find.textContaining('填写本机网址与下面的访问凭据'), findsOneWidget);
    expect(find.text('已新建访问凭据「共享文件夹」。正在等待对方添加本机并完成登记…'), findsOneWidget);

    // 約 3 分鐘後不再自動重讀，改為「刷新」。
    for (var i = 0; i < poolInvitePollTimes; i++) {
      await tester.pump(poolInvitePoll);
    }
    await tester.pump();
    expect(find.text('已新建访问凭据「共享文件夹」。尚未收到对方的登记。对方添加本机后，点击「刷新」。'), findsOneWidget);
    final stopped = opened.api.requests.where((r) => r.$2 == '/pool/peers').length;
    await tester.pump(const Duration(seconds: 9));
    expect(opened.api.requests.where((r) => r.$2 == '/pool/peers').length, stopped);

    peers = [_peerJson(), _peerJson(backendId: 'peer-c', name: 'nas02', serverId: null, reverseCapable: false)];
    await _tapScroll(tester, find.text('刷新'));
    await tester.pump();
    expect(find.text('「nas02」已登记，点击「授权」即可访问此共享文件夹。'), findsOneWidget);
    expect(find.text('连接新的远程执行内核'), findsOneWidget);
    expect(find.text('旧版被动连入'), findsOneWidget);
    // 憑據仍在，可以接著複製。
    expect(find.text('tap_pool_secret'), findsOneWidget);
    await _tapScroll(tester, find.text('授权'));
    expect(patchBody!['peers'], ['peer-b', 'peer-c']);
    expect(find.text('已授权「nas02」访问此共享文件夹'), findsOneWidget);
  });

  testWidgets('經中轉查看時：詳情頁不顯示添加执行内核，也沒有生成配对码與新建访问凭据', (tester) async {
    final share = _shareJson(id: 's1', name: 'api-core', path: '/srv/api-core', peers: const ['peer-b']);
    final opened = await _openPool(tester);
    opened.workspace.remote.capabilities = {'kernelPool': true};
    opened.workspace.relayApi.extra = (method, path, body) {
      if (method == 'GET' && path == '/info') return fakeInfo(capabilities: {'kernelPool': true});
      // 即使那台回報可寫，經中轉時仍只讀。
      if (method == 'GET' && path == '/pool/shares') {
        return {
          'shares': [share],
          'writable': true,
        };
      }
      if (method == 'GET' && path == '/pool/peers') return {'peers': <Object?>[]};
      if (method == 'GET' && path == '/pool/replicas') {
        return {'replicas': <Object>[], 'servers': <Object>[], 'writable': true};
      }
      if (method == 'GET' && path == '/pool/shares/s1') {
        return {...share, 'transactions': <Object?>[], 'writable': true};
      }
      if (method == 'GET' && path.startsWith('/pool/shares/s1/transactions')) {
        return {'transactions': <Object?>[], 'nextBefore': null};
      }
      return null;
    };
    opened.controller.pick('r1');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.textContaining('正在通过中转查看「nas-01」的共享文件夹'), findsOneWidget);
    expect(find.text('共享本地文件夹'), findsNothing);
    await _tapScroll(tester, find.text('api-core'));
    expect(find.text('添加执行内核'), findsNothing);
    expect(find.text('生成配对码'), findsNothing);
    expect(find.text('新建访问凭据'), findsNothing);
    expect(opened.workspace.relayApi.requests.where((r) => r.$2 == '/pairings' || r.$2 == '/tokens'), isEmpty);
  });

  for (final desktop in [true, false]) {
    testWidgets('文字收尾：相對時間帶「前」、A 端歷史與衝突頁顯示 A 端說法、經中轉只留下方單一提示（${desktop ? '電腦' : '手機'}）', (tester) async {
      final share = _shareJson(
        id: 's-pol',
        name: 'demo-repo',
        path: '/srv/demo-repo',
        state: 'blocked',
        blockedTx: 'tx-pol',
      );
      final txResolved = _txJson(
        id: 'tx-old',
        shareId: 's-pol',
        state: 'resolved',
        resolution: 'keep_a',
        writable: false,
      )..['message'] = '「nas-01」上的文件已变化：hello.txt，请拉取后再推送';
      final txBlocked =
          _txJson(
              id: 'tx-pol',
              shareId: 's-pol',
              state: 'recovery_required',
              writable: false,
              items: [
                {
                  'path': 'hello.txt',
                  'before': {'mode': 33188, 'oid': 'aaa', 'bytes': 12},
                  'after': {'mode': 33188, 'oid': 'bbb', 'bytes': 24},
                  'state': 'conflict',
                  'reason': '「nas-01」上的文件已变化：hello.txt，请拉取后再推送',
                  'currentBytes': 18,
                  'currentModifiedAt': testNow - 60000,
                },
              ],
            )
            ..['reason'] = '「nas-01」上的文件已变化：hello.txt，请拉取后再推送'
            ..['message'] = '「nas-01」上的文件已变化：hello.txt，请拉取后再推送';

      final opened = await _openPool(tester, desktop: desktop, section: desktop ? SectionId.sharedFolders : null);
      opened.workspace.remote.capabilities = {'kernelPool': true};
      opened.workspace.relayApi.extra = (method, path, body) {
        if (method == 'GET' && path == '/info') {
          return fakeInfo(capabilities: {'kernelPool': true});
        }
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [share],
            'writable': false,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/replicas') {
          return {'replicas': <Object>[], 'servers': <Object>[], 'writable': false};
        }
        if (method == 'GET' && path == '/pool/shares/s-pol') {
          return {
            ...share,
            'transactions': [txBlocked, txResolved],
            'writable': false,
          };
        }
        if (method == 'GET' && path.startsWith('/pool/shares/s-pol/transactions?')) {
          return {
            'transactions': [txBlocked, txResolved],
            'nextBefore': null,
          };
        }
        if (method == 'GET' && path == '/pool/shares/s-pol/transactions/tx-pol') {
          return txBlocked;
        }
        return null;
      };

      // 切到中轉伺服器「nas-01」
      opened.controller.pick('r1');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      if (!desktop) {
        await _tapScroll(tester, find.text('共享文件夹'));
      }

      // 1. 經中轉只讀清單：只留下方共享資料夾專屬橫幅，不顯示頁首重複的 ServerNote
      expect(find.textContaining('其余服务器分类仅在直接连接时可用'), findsNothing);
      expect(find.text('正在通过中转查看「nas-01」的共享文件夹。开启共享、撤销访问、管理副本与处理冲突请直接连接该执行内核。'), findsOneWidget);
      // 相對時間帶「前」字
      expect(find.textContaining('更新于 1分钟前'), findsOneWidget);

      // 2. 進入 A3 共享詳情：同樣不重複顯示頁首 ServerNote，且歷史列（含已處理）轉寫成 A 端說法並保留檔名
      await _tapScroll(tester, find.text('demo-repo'));
      expect(find.textContaining('其余服务器分类仅在直接连接时可用'), findsNothing);
      expect(find.text('正在通过中转查看「nas-01」的共享文件夹。修改设置、撤销访问与处理冲突请直接连接该执行内核。'), findsOneWidget);
      expect(find.textContaining('本机文件已被修改：hello.txt'), findsAtLeastNWidgets(1));
      expect(find.textContaining('请拉取后再推送'), findsNothing);

      // 3. 進入 A5 衝突頁：同樣只有下方單一中轉提示、本機修改時間帶「前」、不露出推送方建議
      await _tapScroll(tester, find.text('查看冲突详情'));
      expect(find.textContaining('其余服务器分类仅在直接连接时可用'), findsNothing);
      expect(find.text('正在通过中转查看「nas-01」的共享文件夹。处理写回冲突请直接连接该执行内核。'), findsOneWidget);
      expect(find.textContaining('本机修改于 1分钟前'), findsOneWidget);
      expect(find.text('本机文件已被修改'), findsOneWidget);
      expect(find.textContaining('请拉取后再推送'), findsNothing);
      expect(find.textContaining('上的文件已变化'), findsNothing);
    });
  }

  testWidgets('分支名與「本地」標籤：只依 versioned == false 顯示，點擊展開說明，來源暫停顯示暫停橫幅', (tester) async {
    final nonGitShare = {
      ..._shareJson(id: 's-local', name: 'plain-notes', path: '/srv/plain-notes'),
      'branch': 'main',
      'versioned': false,
      'syncState': 'active',
    };
    final gitMainShare = {
      ..._shareJson(id: 's-git', name: 'git-main', path: '/srv/git-main'),
      'branch': 'main',
      'versioned': true,
      'syncState': 'active',
    };
    final pausedShare = {
      ..._shareJson(id: 's-paused', name: 'detached-repo', path: '/srv/detached-repo'),
      'versioned': true,
      'syncState': 'paused_detached',
    };
    final legacyShare = _shareJson(id: 's-old', name: 'legacy-repo', path: '/srv/legacy-repo');

    await _openPool(
      tester,
      desktop: true,
      section: SectionId.sharedFolders,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [nonGitShare, gitMainShare, pausedShare, legacyShare],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/replicas') {
          return {
            'replicas': [
              {
                'id': 'rep-local',
                'serverId': 'srv-a',
                'folderId': 'f-local',
                'name': 'remote-notes',
                'path': '/data/pool/replicas/rep-local',
                'state': 'ready',
                'serverName': 'dev-linux',
                'clonedAt': testNow - 1000,
                'branch': 'main',
                'sourceBranch': 'main',
                'sourceVersioned': false,
                'sourcePaused': false,
                'local': {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
                'sourceChanged': false,
              },
            ],
            'servers': [
              {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
            ],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/servers/srv-a/available') {
          return {
            'shares': [
              {
                'id': 'f-local',
                'name': 'remote-notes',
                'state': 'active',
                'epoch': 1,
                'branch': 'main',
                'versioned': false,
              },
              {
                'id': 'f-avail',
                'name': 'avail-feat',
                'state': 'active',
                'epoch': 1,
                'branch': 'feature-x',
                'versioned': true,
              },
            ],
          };
        }
        if (method == 'GET' && path == '/pool/shares/s-local') {
          return {...nonGitShare, 'transactions': <Object>[], 'writable': true};
        }
        if (method == 'GET' && path == '/pool/shares/s-paused') {
          return {...pausedShare, 'transactions': <Object>[], 'writable': true};
        }
        if (method == 'GET' && path.contains('/transactions')) {
          return {'transactions': <Object>[], 'nextBefore': null};
        }
        return null;
      },
    );

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 總覽頁：nonGitShare 與 rep-local 各有 1 個「本地」標籤；gitMainShare（同為 main 但 versioned=true）與 legacyShare（無 versioned）不顯示。
    expect(find.text('本地'), findsNWidgets(2));
    expect(find.text('feature-x'), findsOneWidget);

    // 進入非 Git 共享詳情：顯示「当前分支」main 與「本地」標籤，點擊顯示「来源文件夹未使用 Git」。
    await _tapScroll(tester, find.text('plain-notes'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('当前分支'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('本地，来源文件夹未使用 Git'));
    await tester.pump();
    expect(find.text('来源文件夹未使用 Git'), findsOneWidget);

    // 返回並進入游離暫停的共享詳情：顯示來源暫停橫幅。
    SplitLevels.of(tester.element(find.text('当前分支')))!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await _tapScroll(tester, find.text('detached-repo'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('当前不在任何分支上，已暂停同步'), findsOneWidget);
  });

  testWidgets('停下的寫回：可繼續寫回不帶 seen、unfinished 只留繼續按鈕、暫停放棄含暫存檔確認與已放棄畫面', (tester) async {
    var txDetail = <String, Object?>{
      'id': 'tx-wait',
      'shareId': 's1',
      'state': 'recovery_required',
      'branch': 'main',
      'source': {'branch': 'other', 'versioned': true, 'syncState': 'active'},
      'waiting': true,
      'seen': null,
      'abandonSeen': 'ab-1',
      'artifacts': true,
      'artifactsPath': '/data/pool/shares/s1/recovery/tx-wait',
      'leftovers': [
        {'path': 'hello.txt', 'file': '.tap-pool-tx-wait-0.old', 'kind': 'original', 'occupied': false},
      ],
      'items': [
        {'path': 'hello.txt', 'state': 'pending'},
      ],
      'writable': true,
      'createdAt': testNow - 10000,
      'updatedAt': testNow - 5000,
    };
    Map<String, Object?>? lastResolveBody;
    Map<String, Object?>? lastAbandonBody;
    var retryCount = 0;

    final share = _shareJson(
      id: 's1',
      name: 'wait-repo',
      path: '/srv/wait-repo',
      state: 'blocked',
      blockedTx: 'tx-wait',
    );
    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [share],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/replicas') {
          return {'replicas': <Object>[], 'servers': <Object>[], 'writable': true};
        }
        if (method == 'GET' && path == '/pool/shares/s1') {
          return {
            ...share,
            'transactions': [txDetail],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/shares/s1/transactions/tx-wait') {
          return txDetail;
        }
        if (method == 'POST' && path == '/pool/shares/s1/transactions/tx-wait/resolve') {
          lastResolveBody = (body! as Map).cast<String, Object?>();
          retryCount++;
          if (retryCount == 1) {
            throw const ApiError('来源当前在 other，尚未切换回 main', 409, {'code': 'waiting_branch'});
          }
          txDetail = {...txDetail, 'state': 'resolved', 'resolution': 'retry', 'waiting': false, 'unfinished': null};
          return {'id': 'tx-wait', 'state': 'resolved', 'resolution': 'retry'};
        }
        if (method == 'POST' && path == '/pool/shares/s1/transactions/tx-wait/abandon') {
          lastAbandonBody = (body! as Map).cast<String, Object?>();
          txDetail = {
            ...txDetail,
            'state': 'abandoned',
            'waiting': false,
            'abandonSeen': null,
            'message': '已放弃这次写回，提交仍保留在共享历史中',
            'artifactsExpireAt': testNow + 86400000 * 30,
          };
          return {
            'id': 'tx-wait',
            'state': 'abandoned',
            'message': '已放弃这次写回，提交仍保留在共享历史中',
            'leftovers': txDetail['leftovers'],
          };
        }
        return null;
      },
    );

    await _tapScroll(tester, find.text('wait-repo'));
    await tester.pump(const Duration(milliseconds: 300));
    await _tapScroll(tester, find.text('处理冲突').first);
    await tester.pump(const Duration(milliseconds: 300));

    // 1. 暫停等待切換：顯示暫停文字、放棄寫回、重试，且不顯示四種處理方式。
    expect(find.text('请切换回 main 后继续；如果这个分支已经删除或改名，可以放弃写回。'), findsOneWidget);
    expect(find.text('处理方式（四选一，套用到剩余全部项目）'), findsNothing);
    expect(find.text('未检测到冲突文件'), findsNothing);

    // 點「重试」：送 {action: 'retry'} 不帶 seen；後端回 waiting_branch 時顯示訊息並重讀。
    await _tapScroll(tester, find.text('重试'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(lastResolveBody, {'action': 'retry'});
    expect(find.text('来源当前在 other，尚未切换回 main'), findsOneWidget);

    // 點「放弃写回」：確認框列出規定文字與 leftovers。
    await _tapScroll(tester, find.text('放弃写回'));
    await tester.pump();
    expect(find.text('放弃后，共享会恢复同步，文件夹里的文件保持现状：已写入的不会还原，未写入的不会补上。提交仍保留在 main 的共享历史中，备份保留 30 天。'), findsOneWidget);
    expect(find.text('hello.txt 的原内容在 .tap-pool-tx-wait-0.old，原位置目前没有文件，请自行改回原来的名称。'), findsWidgets);

    // 確認放棄：等危險按鈕解除保護後點擊，送 {"seen": "ab-1"} 並顯示「已放弃写回」、leftovers、artifactsPath 與「清除备份」。
    await tester.pump(const Duration(seconds: 2));
    await _tapScroll(tester, find.widgetWithText(ArmedDangerButton, '放弃写回'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(lastAbandonBody, {'seen': 'ab-1'});
    expect(find.text('已放弃写回'), findsWidgets);
    expect(find.text('/data/pool/shares/s1/recovery/tx-wait'), findsOneWidget);
    expect(find.text('清除备份'), findsOneWidget);
  });

  testWidgets('停下的寫回：unfinished 只留继续写回、leftovers 為 null 不寫沒有、唯讀不給按鈕', (tester) async {
    var txDetail = <String, Object?>{
      'id': 'tx-u',
      'shareId': 's1',
      'state': 'recovery_required',
      'backendId': 'peer-b',
      'branch': 'feature-b',
      'source': {'branch': 'feature-b', 'versioned': true, 'syncState': 'active'},
      'waiting': false,
      'unfinished': 'apply_b',
      'seen': 'seen-u',
      'abandonSeen': null,
      'leftovers': null,
      'items': [
        {'path': 'a.txt', 'state': 'applied'},
        {'path': 'b.txt', 'state': 'pending'},
      ],
      'writable': true,
      'createdAt': testNow - 10000,
      'updatedAt': testNow - 5000,
    };
    Map<String, Object?>? resolveBody;
    final share = _shareJson(id: 's1', name: 'u-repo', path: '/srv/u-repo', state: 'blocked', blockedTx: 'tx-u');

    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [share],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/replicas') {
          return {'replicas': <Object>[], 'servers': <Object>[], 'writable': true};
        }
        if (method == 'GET' && path == '/pool/shares/s1') {
          return {
            ...share,
            'transactions': [txDetail],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/shares/s1/transactions/tx-u') return txDetail;
        if (method == 'POST' && path == '/pool/shares/s1/transactions/tx-u/resolve') {
          resolveBody = (body! as Map).cast<String, Object?>();
          txDetail = {...txDetail, 'state': 'resolved', 'resolution': 'apply_b', 'unfinished': null};
          return {'id': 'tx-u', 'state': 'resolved', 'resolution': 'apply_b'};
        }
        return null;
      },
    );

    await _tapScroll(tester, find.text('u-repo'));
    await tester.pump(const Duration(milliseconds: 300));
    await _tapScroll(tester, find.text('处理冲突').first);
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.textContaining('上次选择的“采用「mac-studio」的版本”尚未完成，可以继续。'), findsOneWidget);
    expect(find.text('继续写回'), findsOneWidget);
    expect(find.text('放弃写回'), findsNothing);
    expect(find.text('处理方式（四选一，套用到剩余全部项目）'), findsNothing);
    expect(find.textContaining('没有暂存'), findsNothing);

    await _tapScroll(tester, find.text('继续写回'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(resolveBody, {'action': 'retry'});
    expect(find.text('该目录的写回冲突已处理完成，同步已恢复'), findsOneWidget);
  });

  testWidgets('停下的寫回：唯讀模式不顯示繼續與放棄按鈕，已放棄收尾未完成時僅提示重試不給按鈕', (tester) async {
    final txDetail = <String, Object?>{
      'id': 'tx-ro',
      'shareId': 's1',
      'state': 'abandoned',
      'branch': 'main',
      'message': '已放弃这次写回，提交仍保留在共享历史中',
      'abandonSeen': 'tx-ro',
      'artifacts': true,
      'leftovers': null,
      'writable': false,
      'createdAt': testNow - 10000,
      'updatedAt': testNow - 5000,
    };
    final share = _shareJson(id: 's1', name: 'ro-repo', path: '/srv/ro-repo', state: 'active');
    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [share],
            'writable': false,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/replicas') {
          return {'replicas': <Object>[], 'servers': <Object>[], 'writable': false};
        }
        if (method == 'GET' && path == '/pool/shares/s1') {
          return {
            ...share,
            'transactions': [txDetail],
            'writable': false,
          };
        }
        if (method == 'GET' && path == '/pool/shares/s1/transactions/tx-ro') return txDetail;
        return null;
      },
    );

    await _tapScroll(tester, find.text('ro-repo'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已放弃写回'), findsOneWidget);
    await _tapScroll(tester, find.text('已放弃写回'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('放弃写回尚未完成，请再试一次。'), findsOneWidget);
    expect(find.text('放弃写回'), findsNothing);
    expect(find.text('清除备份'), findsNothing);
  });

  testWidgets('停下的寫回：seen 與 abandonSeen 同時有值時顯示四種處理方式並可放棄', (tester) async {
    final txBoth = <String, Object?>{
      'id': 'tx-both',
      'shareId': 's1',
      'state': 'recovery_required',
      'branch': null,
      'source': {'branch': 'release-1', 'versioned': true, 'syncState': 'active'},
      'waiting': false,
      'seen': 'seen-both',
      'abandonSeen': 'ab-both',
      'items': [
        {'path': 'README.md', 'state': 'conflict', 'reason': '本机文件已被修改'},
      ],
      'writable': true,
      'createdAt': testNow - 10000,
      'updatedAt': testNow - 5000,
    };
    final s1 = _shareJson(
      id: 's1',
      name: 'legacy-git',
      path: '/srv/legacy-git',
      state: 'blocked',
      blockedTx: 'tx-both',
    );

    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [s1],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/replicas') {
          return {'replicas': <Object>[], 'servers': <Object>[], 'writable': true};
        }
        if (method == 'GET' && path == '/pool/shares/s1') {
          return {
            ...s1,
            'transactions': [txBoth],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/shares/s1/transactions/tx-both') return txBoth;
        return null;
      },
    );

    await _tapScroll(tester, find.text('legacy-git'));
    await tester.pump(const Duration(milliseconds: 300));
    await _tapScroll(tester, find.text('处理冲突').first);
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('写回已停止 · 等待选择处理方式'), findsOneWidget);
    expect(find.text('这次推送没有记录分支，写回已停止。请查看文件后选择处理方式，选择后写入当前分支 release-1；也可以放弃写回。'), findsOneWidget);
    expect(find.text('处理方式（四选一，套用到剩余全部项目）'), findsOneWidget);
    expect(find.text('放弃写回'), findsOneWidget);
    expect(find.text('确认处理并恢复同步'), findsOneWidget);

    await _tapScroll(tester, find.text('放弃写回'));
    await tester.pump();
    expect(find.textContaining('放弃后，共享会恢复同步，文件夹里的文件保持现状'), findsOneWidget);
  });

  testWidgets('停下的寫回：pausedAbandon 標題只寫写回已暂停，說明優先呈現後端 reason', (tester) async {
    final txReason = <String, Object?>{
      'id': 'tx-reason',
      'shareId': 's2',
      'state': 'recovery_required',
      'branch': 'main',
      'source': {'branch': 'other', 'versioned': true, 'syncState': 'active'},
      'waiting': true,
      'seen': null,
      'abandonSeen': 'ab-reason',
      'reason': '来源文件夹已改为由 Git 管理，暂停自动写回',
      'items': [
        {'path': 'hello.txt', 'state': 'pending'},
      ],
      'writable': true,
      'createdAt': testNow - 10000,
      'updatedAt': testNow - 5000,
    };
    final s2 = _shareJson(
      id: 's2',
      name: 'reason-repo',
      path: '/srv/reason-repo',
      state: 'blocked',
      blockedTx: 'tx-reason',
    );

    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [s2],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/replicas') {
          return {'replicas': <Object>[], 'servers': <Object>[], 'writable': true};
        }
        if (method == 'GET' && path == '/pool/shares/s2') {
          return {
            ...s2,
            'transactions': [txReason],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/shares/s2/transactions/tx-reason') return txReason;
        return null;
      },
    );

    await _tapScroll(tester, find.text('reason-repo'));
    await tester.pump(const Duration(milliseconds: 300));
    await _tapScroll(tester, find.text('处理冲突').first);
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('写回已暂停'), findsOneWidget);
    expect(find.text('来源文件夹已改为由 Git 管理，暂停自动写回。不再需要这次写回时，可以放弃写回。'), findsOneWidget);
    expect(find.text('放弃写回'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('A 端找不到 .git（paused_no_git）：總覽與詳情提示、當前分支文字、可寫走現有重建確認、唯讀不顯示按鈕', (tester) async {
    var writable = true;
    var rebuilt = false;
    final noGitShare = {
      ..._shareJson(id: 's-nogit', name: 'missing-git-repo', path: '/srv/missing-git-repo'),
      'versioned': true,
      'syncState': 'paused_no_git',
    };

    Future<void> openPage() async {
      await _openPool(
        tester,
        handler: (method, path, body) {
          if (method == 'GET' && path == '/pool/shares') {
            return {
              'shares': [noGitShare],
              'writable': writable,
            };
          }
          if (method == 'GET' && path == '/pool/peers') {
            return {
              'peers': [_peerJson()],
            };
          }
          if (method == 'GET' && path == '/pool/replicas') {
            return {'replicas': <Object>[], 'servers': <Object>[], 'writable': writable};
          }
          if (method == 'GET' && path == '/pool/shares/s-nogit') {
            return {...noGitShare, 'transactions': <Object>[], 'writable': writable};
          }
          if (method == 'POST' && path == '/pool/shares/s-nogit/rebuild') {
            rebuilt = true;
            return {...noGitShare, 'epoch': 2, 'versioned': false, 'branch': 'main', 'syncState': 'active'};
          }
          return null;
        },
      );
    }

    await openPage();
    // 總覽副行寫「未找到原 Git 仓库，已暂停同步」。
    expect(find.textContaining('未找到原 Git 仓库，已暂停同步'), findsOneWidget);

    // 進詳情核對標題、說明、當前分支與右側「重建共享历史」按鈕。
    await _tapScroll(tester, find.text('missing-git-repo'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('未找到原 Git 仓库，已暂停同步'), findsOneWidget);
    expect(
      find.text('共享的文件夹原来由 Git 管理，现在找不到 .git。放回 .git 后将自动恢复同步；如果不再使用 Git，请重建共享历史，对方需要重新取得副本，原有副本会保留。'),
      findsOneWidget,
    );
    expect(find.text('未找到原 Git 仓库（已暂停同步）'), findsOneWidget);
    // 提示條右側 + 底部危險區各有 1 顆「重建共享历史」。
    expect(find.text('重建共享历史'), findsNWidgets(2));

    // 點擊提示條右側的「重建共享历史」，展開同一頁底部現有的 DangerAction 確認框並完成重建。
    await tester.tap(find.text('重建共享历史').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('已经复制到其他执行内核的数据无法收回'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 700));
    await _tapScroll(tester, find.text('重建共享历史').last);
    expect(rebuilt, isTrue);
    expect(find.textContaining('已重建共享历史（第 2 代）'), findsOneWidget);
  });

  testWidgets('A 端找不到 .git（paused_no_git）唯讀模式：提示條右側不顯示重建共享历史按鈕', (tester) async {
    final noGitShare = {
      ..._shareJson(id: 's-nogit', name: 'missing-git-repo', path: '/srv/missing-git-repo'),
      'versioned': true,
      'syncState': 'paused_no_git',
    };
    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [noGitShare],
            'writable': false,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [_peerJson()],
          };
        }
        if (method == 'GET' && path == '/pool/replicas') {
          return {'replicas': <Object>[], 'servers': <Object>[], 'writable': false};
        }
        if (method == 'GET' && path == '/pool/shares/s-nogit') {
          return {...noGitShare, 'transactions': <Object>[], 'writable': false};
        }
        return null;
      },
    );
    await _tapScroll(tester, find.text('missing-git-repo'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('未找到原 Git 仓库，已暂停同步'), findsOneWidget);
    expect(find.text('重建共享历史'), findsNothing);
  });

  testWidgets('B 端總覽：副本列與可添加共享照 sourceState／syncState 區分 paused_no_git、paused_other 與舊版無 sourceState', (tester) async {
    await _openPool(
      tester,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {'shares': <Object>[], 'writable': true};
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {'peers': <Object>[]};
        }
        if (method == 'GET' && path == '/pool/replicas') {
          return {
            'writable': true,
            'servers': [
              {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
            ],
            'replicas': [
              {
                'id': 'r-nogit',
                'serverId': 'srv-a',
                'folderId': 'f-nogit',
                'name': 'rep-nogit',
                'path': '/rep/nogit',
                'state': 'ready',
                'serverName': 'dev-linux',
                'clonedAt': testNow - 1000,
                'branch': 'main',
                'sourceBranch': 'main',
                'sourceVersioned': true,
                'sourcePaused': true,
                'sourceState': 'paused_no_git',
              },
              {
                'id': 'r-other',
                'serverId': 'srv-a',
                'folderId': 'f-other',
                'name': 'rep-other',
                'path': '/rep/other',
                'state': 'ready',
                'serverName': 'dev-linux',
                'clonedAt': testNow - 1000,
                'branch': 'main',
                'sourceBranch': 'main',
                'sourceVersioned': true,
                'sourcePaused': true,
                'sourceState': 'paused_other',
              },
              {
                'id': 'r-legacy',
                'serverId': 'srv-a',
                'folderId': 'f-legacy',
                'name': 'rep-legacy',
                'path': '/rep/legacy',
                'state': 'ready',
                'serverName': 'dev-linux',
                'clonedAt': testNow - 1000,
                'branch': 'main',
                'sourceBranch': 'main',
                'sourcePaused': true,
              },
            ],
          };
        }
        if (method == 'GET' && path == '/pool/servers/srv-a/available') {
          return {
            'shares': [
              {
                'id': 'f-nogit',
                'name': 'rep-nogit',
                'state': 'active',
                'versioned': true,
                'syncState': 'paused_no_git',
              },
              {'id': 'f-other', 'name': 'rep-other', 'state': 'active', 'versioned': true, 'syncState': 'paused_other'},
              {
                'id': 'f-legacy',
                'name': 'rep-legacy',
                'state': 'active',
                'versioned': true,
                'syncState': 'paused_detached',
              },
              {
                'id': 'f-av-nogit',
                'name': 'avail-nogit',
                'state': 'active',
                'versioned': true,
                'syncState': 'paused_no_git',
              },
              {
                'id': 'f-av-other',
                'name': 'avail-other',
                'state': 'active',
                'versioned': true,
                'syncState': 'paused_other',
              },
            ],
          };
        }
        return null;
      },
    );

    expect(find.text('「dev-linux」未找到原 Git 仓库，已暂停同步'), findsNWidgets(2));
    expect(find.text('「dev-linux」已暂停同步'), findsNWidgets(2));
    expect(find.text('「dev-linux」当前不在任何分支上，已暂停同步'), findsOneWidget);
  });
}
