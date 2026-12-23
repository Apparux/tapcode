import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/servers.dart';
import 'package:tap_code/pages/server_switch.dart';
import 'package:tap_code/state/draft_store.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/ui/controls.dart';

import 'login_test.dart' show phone, wrap;

const a = Server(id: 'a', name: '本机', address: 'http://a', token: 'a-token');
const b = Server(id: 'b', name: '远端', address: 'http://b', token: 'b-token');

class _FailedStore extends MemoryStore {
  _FailedStore() : super([a, b]);
  @override
  Future<void> save(List<Server> servers) async => throw StateError('保存失败');
}

void main() {
  test('旧数据默认首台；选择持久保存且重新登录保留选择，保存失败不改变当前服务器', () async {
    final store = MemoryStore([a, b]);
    final servers = Servers(store);
    await servers.load();
    expect(servers.active!.id, 'a');
    await servers.select('b');
    await servers.add(b.copyWith(token: 'new-token'), remember: true);
    final reopened = Servers(store);
    await reopened.load();
    expect(reopened.active!.id, 'b');
    expect(reopened.active!.token, 'new-token');
    expect(reopened.list.map((s) => s.id), ['a', 'b']);
    final failing = Servers(_FailedStore());
    await failing.load();
    await expectLater(failing.select('b'), throwsStateError);
    expect(failing.active!.id, 'a');
    servers.dispose();
    reopened.dispose();
    failing.dispose();
  });

  test('导览按根服务器分别保存，首台移转旧值，主题与字体仍为设备共用', () {
    final prefs = Prefs.memory({'lastSession': 'old-a', 'lastProject': 'a-project', 'theme': 'default'});
    prefs.useWorkspace('a', migrate: true);
    expect(prefs.lastSession, 'old-a');
    prefs.useWorkspace('b');
    expect(prefs.lastSession, isNull);
    expect(prefs.lastProject, isNull);
    prefs.lastSession = 'b-session';
    prefs.useWorkspace('a');
    expect(prefs.lastSession, 'old-a');
    prefs.useWorkspace('b');
    expect(prefs.lastSession, 'b-session');
    expect(prefs.theme, 'default');
    // 側欄折疊狀態依直連伺服器分別持久化。
    prefs.sidebarCollapsed = {'p-b', 'server:relay1'};
    prefs.endedOpen = {'p-b'};
    prefs.useWorkspace('a');
    expect(prefs.sidebarCollapsed, isEmpty);
    expect(prefs.endedOpen, isEmpty);
    prefs.sidebarCollapsed = {'p-a'};
    prefs.useWorkspace('b');
    expect(prefs.sidebarCollapsed, {'p-b', 'server:relay1'});
    expect(prefs.endedOpen, {'p-b'});
    prefs.useWorkspace('a');
    expect(prefs.sidebarCollapsed, {'p-a'});
    // 側欄伺服器範圍篩選亦依直連工作區分別持久化。
    prefs.sidebarServerScope = 'srv-build';
    prefs.useWorkspace('b');
    expect(prefs.sidebarServerScope, isNull);
    prefs.sidebarServerScope = rootServerScope;
    prefs.useWorkspace('a');
    expect(prefs.sidebarServerScope, 'srv-build');
    prefs.sidebarServerScope = null;
    expect(prefs.sidebarServerScope, isNull);
    prefs.dispose();
  });

  test('切换保存失败时保留原服务器并交回可见错误', () async {
    final servers = Servers(_FailedStore());
    await servers.load();
    final workspace = Workspace(servers);
    await expectLater(workspace.switchTo('b'), throwsStateError);
    expect(servers.active!.id, 'a');
    expect(workspace.switching, isFalse);
    expect(workspace.switchError, contains('切换失败'));
    workspace.dispose();
    servers.dispose();
  });

  test('切换保留两台草稿与凭据，同名新会话草稿互不覆盖', () async {
    final servers = Servers(MemoryStore([a, b]));
    await servers.load();
    final drafts = DraftStore.memory({'new': '原有草稿'})..watch(servers);
    expect(drafts.text('new'), '原有草稿');
    drafts.change('new', '本机草稿');
    drafts.change('session', '本机会话草稿');
    await servers.select('b');
    expect(drafts.text('new'), '');
    expect(drafts.text('session'), '');
    drafts.change('new', '远端草稿');
    drafts.change('session', '远端会话草稿');
    await servers.select('a');
    expect(drafts.text('new'), '本机草稿');
    expect(drafts.text('session'), '本机会话草稿');
    await servers.select('b');
    expect(drafts.text('new'), '远端草稿');
    expect(drafts.text('session'), '远端会话草稿');
    drafts.flush();
    expect(servers.list.map((s) => s.token), ['a-token', 'b-token']);
    servers.dispose();
  });

  testWidgets('选择目标一步直接返回目标，不主动修改原服务器状态', (tester) async {
    final servers = Servers(MemoryStore([a, b]));
    await servers.load();
    Server? selected;
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) =>
              TapButton(label: '选择服务器', onPressed: () async => selected = await showServerSwitch(context, servers)),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.text('选择服务器'));
    await tester.pumpAndSettle();
    expect(find.text('切换至其他直连服务器'), findsOneWidget);
    expect(find.text('点击即切换，正在运行的任务、草稿与凭据均保留。'), findsOneWidget);
    // L8：點擊目標伺服器一步直接返回（由工作區切換並附撤銷 Toast），不再二次確認。
    await tester.tap(find.text('远端'));
    await tester.pumpAndSettle();
    expect(selected!.id, 'b');
    expect(servers.active!.id, 'a');
    servers.dispose();
  });

  test('准确区分本机回路与远端直连服务器，远端直连不误标为「本机」', () {
    const loopback = Server(id: 'l1', name: '本机', address: 'http://127.0.0.1:3001', token: 't');
    const remoteMisnamed = Server(id: 'r1', name: '本机', address: 'https://tokyo.example.com:3001', token: 't');
    const remoteNamed = Server(id: 'r2', name: '东京节点', address: 'https://tokyo.example.com:3001', token: 't');

    expect(isLocalServerRecord(loopback), isTrue);
    expect(isLocalServerRecord(remoteMisnamed), isFalse);
    expect(isLocalServerRecord(remoteNamed), isFalse);

    final localSpace = ServerSpace(loopback);
    final remoteMisnamedSpace = ServerSpace(remoteMisnamed);
    final remoteNamedSpace = ServerSpace(remoteNamed);
    addTearDown(() {
      localSpace.dispose();
      remoteMisnamedSpace.dispose();
      remoteNamedSpace.dispose();
    });

    expect(isLocalRootSpace(localSpace), isTrue);
    expect(rootServerDisplayName(localSpace), '本机');
    expect(isLocalRootSpace(remoteMisnamedSpace), isFalse);
    expect(rootServerDisplayName(remoteMisnamedSpace), 'tokyo.example.com:3001');
    expect(rootServerDisplayName(remoteNamedSpace), '东京节点');
  });

  testWidgets('统一切换面板：包含当前工作区筛选、已断开中转点击即连、切换其他直连与管理服务器入口', (tester) async {
    const currentDirect = Server(id: 'vps', name: '新加坡节点', address: 'https://sg.example.com', token: 't1');
    const savedDirect = Server(id: 'home', name: '家里 Mac', address: 'https://mac.example.com', token: 't2');
    final servers = Servers(MemoryStore([currentDirect, savedDirect]));
    await servers.load();
    final workspace = _FakeSwitchWorkspace(servers);
    addTearDown(() {
      workspace.dispose();
      servers.dispose();
    });

    String? chosenScope = '__untouched__';
    var manageTapped = 0;
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => TapButton(
            label: '打开连接面板',
            onPressed: () => showServerSwitch(
              context,
              servers,
              link: Link.online,
              workspace: workspace,
              serverScope: chosenScope == '__untouched__' ? null : chosenScope,
              onSelectScope: (next) => chosenScope = next,
              onManageServers: () => manageTapped++,
            ),
          ),
        ),
        Brightness.light,
      ),
    );

    await tester.tap(find.text('打开连接面板'));
    await tester.pumpAndSettle();
    expect(find.text('连接与工作区筛选'), findsOneWidget);
    expect(find.text('当前工作区筛选'), findsOneWidget);
    expect(find.text('全部连接（2 台）'), findsOneWidget);
    expect(find.text('当前直连'), findsOneWidget);
    expect(find.text('中转'), findsNWidgets(2));
    expect(find.text('切换至其他直连服务器'), findsOneWidget);
    expect(find.text('直连 · 已保存'), findsOneWidget);
    expect(find.text('添加或管理服务器…'), findsOneWidget);

    // 1) 點選在線中轉伺服器：切換範圍篩選至該中轉機。
    await tester.tap(find.text('build-01'));
    await tester.pumpAndSettle();
    expect(chosenScope, 'srv-bero');

    // 2) 點選已斷開中轉伺服器：觸發連接。
    await tester.tap(find.text('打开连接面板'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('备用编译机'));
    await tester.pumpAndSettle();
    expect(workspace.connections, [('srv-idle', true)]);

    // 3) 點選底部「添加或管理服务器…」：關閉面板並觸發管理回呼。
    await tester.tap(find.text('打开连接面板'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加或管理服务器…'));
    await tester.pumpAndSettle();
    expect(manageTapped, 1);
  });
}

class _FakeSwitchWorkspace extends Workspace {
  _FakeSwitchWorkspace(super.servers) {
    rootSpace
      ..loaded = true
      ..link = Link.online
      ..sessions = [
        Session.fromJson({
          'id': 's1',
          'projectId': 'p1',
          'title': 'claude',
          'agent': 'claude',
          'createdAt': 1000,
          'status': 'running',
        }),
      ];
    onlineRelay
      ..remote = const RemoteServer(id: 'srv-bero', name: 'build-01', url: 'http://10.0.0.2:3001', state: 'online')
      ..link = Link.online
      ..loaded = true;
    offRelay
      ..remote = const RemoteServer(id: 'srv-idle', name: '备用编译机', url: 'http://10.0.0.3:3001', state: 'disconnected')
      ..link = Link.disconnected
      ..loaded = false;
  }

  final rootSpace = ServerSpace(const Server(id: 'vps', name: '新加坡节点', address: 'https://sg.example.com', token: 't1'));
  final onlineRelay = ServerSpace(
    const Server(id: 'srv-bero', name: 'build-01', address: 'http://10.0.0.2:3001', token: 't'),
    relay: 'srv-bero',
  );
  final offRelay = ServerSpace(
    const Server(id: 'srv-idle', name: '备用编译机', address: 'http://10.0.0.3:3001', token: 't'),
    relay: 'srv-idle',
  );
  final connections = <(String, bool)>[];

  @override
  List<ServerSpace> get spaces => [rootSpace, onlineRelay];

  @override
  List<ServerSpace> get relays => [onlineRelay, offRelay];

  @override
  Future<void> setConnection(String server, bool connected) async {
    connections.add((server, connected));
  }

  @override
  void dispose() {
    rootSpace.dispose();
    onlineRelay.dispose();
    offRelay.dispose();
    super.dispose();
  }
}
