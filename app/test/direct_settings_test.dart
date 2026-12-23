// 直接連接第二台伺服器的設定頁（App 才有，lib/pages/settings/server_settings.dart）：
// - 清單裡標「直接连接」，兩種添加各一列、寫明差別；每台的頁改名（只改這台裝置上的）、斷開與連接、移除；登入失效時
//   「重新登录」只填憑據。
// - 記住的伺服器存得回圖示與斷開（lib/state/servers.dart）；會話欄那一組的說明。
// 這一檔用測試 binding 給的假 HttpClient（一律回 400）；要真的連假後端的在 direct_server_test.dart。
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/logic/pair_link.dart' show scannedLoopbackNeedsLanMessage;
import 'package:tap_code/logic/servers.dart';
import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/pages/login.dart' show PairPhone;
import 'package:tap_code/pages/qr_scan.dart' show debugPairScanner;
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';

import 'golden_tones.dart';
import 'login_test.dart' show phone, wrap;
import 'settings_test.dart' show FakeApi, FakeSpace, tapText;

/// 設定頁只保留目前根，其他已保存憑據不建立工作區或連線。
class DirectWorkspace extends Workspace {
  DirectWorkspace(this.remembered) : super(Servers(MemoryStore()));

  final Servers remembered;
  final api = FakeApi();
  late final space = FakeSpace(api);

  @override
  List<ServerSpace> get spaces => [space];

  @override
  List<ServerSpace> get relays => const [];

  @override
  List<ServerSpace> get directs => const [];

  @override
  Future<void> reloadServers() async {}
}

class _Opener extends StatefulWidget {
  const _Opener({required this.open});

  final Future<void> Function(BuildContext context) open;

  @override
  State<_Opener> createState() => _OpenerState();
}

class _OpenerState extends State<_Opener> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.open(context));
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

/// 打開設定「访问与连接 → 服务器与连接」（手機）：記住本機 b1 與 [others]。
Future<({Servers servers, DirectWorkspace workspace})> openServers(
  WidgetTester tester, {
  List<Server> others = const [],
  Brightness brightness = Brightness.light,
}) => _openServerSection(tester, '服务器与连接', others: others, brightness: brightness);

/// 相容舊測試輔助函式（原「已保存的服务器」已統一整併至「服务器与连接」）。
Future<({Servers servers, DirectWorkspace workspace})> openSavedServers(
  WidgetTester tester, {
  List<Server> others = const [],
  Brightness brightness = Brightness.light,
}) => _openServerSection(tester, '服务器与连接', others: others, brightness: brightness);

Future<({Servers servers, DirectWorkspace workspace})> _openServerSection(
  WidgetTester tester,
  String sectionLabel, {
  List<Server> others = const [],
  Brightness brightness = Brightness.light,
}) async {
  final servers = Servers(
    MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1'), ...others]),
  );
  await servers.load();
  final workspace = DirectWorkspace(servers);
  await phone(tester);
  await tester.pumpWidget(
    wrap(
      _Opener(
        open: (context) => showSettings(context, workspace: workspace, prefs: Prefs.memory(), servers: servers),
      ),
      brightness,
    ),
  );
  await tester.pumpAndSettle();
  await tapText(tester, sectionLabel);
  return (servers: servers, workspace: workspace);
}

const nas = Server(id: 'd2', name: '构建机', address: 'http://127.0.0.1:9', token: 'secret', device: 'dev2');

void main() {
  test('记住的服务器：图示与断开存得回来；换掉同一台时留在原本的位置', () async {
    final store = MemoryStore();
    final servers = Servers(store);
    await servers.load();
    await servers.add(const Server(id: 'a', name: 'A', address: 'http://a', token: 't1'), remember: true);
    await servers.add(const Server(id: 'b', name: 'B', address: 'http://b', token: 't2'), remember: true);
    await servers.update('b', (server) => server.copyWith(icon: 'cloud', off: true));
    final saved = Server.fromJson(jsonDecode(jsonEncode((await store.load()).last.toJson())) as Map<String, dynamic>);
    expect((saved.icon, saved.off, saved.token), ('cloud', true, 't2'));
    // 舊的資料沒有這兩欄。
    final old = Server.fromJson({'id': 'x', 'name': 'X', 'address': 'http://x', 'token': 't'});
    expect((old.icon, old.off), (null, false));
    await servers.update('b', (server) => server.copyWith(clearIcon: true, off: false));
    expect((servers.list.last.icon, servers.list.last.off), (null, false));
    // 重新登入第一台：照舊是第一台（本機）。
    await servers.add(const Server(id: 'a', name: 'A', address: 'http://a', token: 't9'), remember: true);
    expect([for (final server in servers.list) (server.id, server.token)], [('a', 't9'), ('b', 't2')]);
    // 沒有的那台不動。
    await servers.update('zz', (server) => server.copyWith(name: '?'));
    expect(servers.list.length, 2);
  });

  test('会话栏那一组的说明：直接连接的那台登录失效时请重新登录', () {
    const server = RemoteServer(id: 'd2', name: '构建机', url: 'http://10.0.0.2:3001', state: 'unauthorized');
    expect(groupNote(Link.denied, server, direct: true), '此设备在这台服务器上的登录已失效，请重新登录。');
    expect(groupNote(Link.denied, server), '本机在这台服务器上的登录已失效，请重新连接。');
  });

  group('设置的「服务器与连接」统一页面与表单', () {
    for (final brightness in lightOnly) {
      testWidgets('统一展示当前连接的主工作区、多机同屏中转服务器与此设备保存的直连服务器（${brightness.name}）', (tester) async {
        await openServers(tester, others: const [nas], brightness: brightness);
        expect(find.text('当前连接的主工作区'), findsOneWidget);
        expect(find.text('当前连接'), findsOneWidget);
        expect(find.text('此设备直连'), findsWidgets);
        expect(find.text('改名与图示'), findsOneWidget);
        expect(find.text('退出登录'), findsOneWidget);

        expect(find.text('多机同屏 · 中转服务器'), findsOneWidget);
        expect(find.bySemanticsLabel(RegExp(r'^nas-01，')), findsOneWidget);
        expect(find.text('中转'), findsOneWidget);
        expect(find.bySemanticsLabel(RegExp(r'^添加服务器')), findsOneWidget);

        expect(find.text('此设备保存的其他直连服务器'), findsOneWidget);
        expect(find.bySemanticsLabel(RegExp(r'^构建机，直连，')), findsOneWidget);
        expect(find.text('直连'), findsOneWidget);
        expect(find.text('切换连接'), findsOneWidget);
        expect(find.text('管理'), findsOneWidget);
        expect(find.bySemanticsLabel(RegExp(r'^直接连接服务器')), findsOneWidget);

        // 「管理执行内核」已自清單中間移至頁尾輕量連結。
        expect(find.text('管理执行内核'), findsNothing);
        await tester.ensureVisible(find.text('前往更新与维护执行内核'));
        expect(find.text('前往更新与维护执行内核'), findsOneWidget);

        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/settings_servers_direct_${brightness.name}.png'),
        );
      });
    }

    for (final brightness in lightOnly) {
      testWidgets('统一添加服务器表单：支持直连与中转双模式、访问令牌显隐切换及配对码 / 扫码（${brightness.name}）', (tester) async {
        await openSavedServers(tester, brightness: brightness);
        await tester.ensureVisible(find.bySemanticsLabel(RegExp(r'^直接连接服务器')));
        await tester.pumpAndSettle();
        await tester.tap(find.bySemanticsLabel(RegExp(r'^直接连接服务器')));
        await tester.pumpAndSettle();

        expect(find.text('此设备直连'), findsWidgets);
        expect(find.text('经当前主机中转'), findsOneWidget);
        expect(find.bySemanticsLabel('网址'), findsOneWidget);
        expect(find.bySemanticsLabel('访问令牌'), findsAtLeastNWidgets(1));
        expect(find.bySemanticsLabel('显示访问令牌'), findsOneWidget);

        await tester.tap(find.bySemanticsLabel('显示访问令牌'));
        await tester.pumpAndSettle();
        expect(find.bySemanticsLabel('隐藏访问令牌'), findsOneWidget);
        await tester.tap(find.bySemanticsLabel('隐藏访问令牌'));
        await tester.pumpAndSettle();

        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/settings_server_direct_form_${brightness.name}.png'),
        );

        await tapText(tester, '8 位配对码');
        expect(find.bySemanticsLabel('配对码'), findsOneWidget);
        expect(find.text('配对'), findsOneWidget);

        // 切換到「经当前主机中转」後，主操作鈕改為「连接」，切回「访问令牌」亦保留眼睛顯隱按鈕。
        await tapText(tester, '经当前主机中转');
        expect(find.text('连接'), findsOneWidget);
        await tapText(tester, '访问令牌');
        expect(find.bySemanticsLabel('显示访问令牌'), findsOneWidget);
      });
    }

    testWidgets('统一添加服务器扫码防覆盖：未填网址扫到 127.0.0.1 时提示填局域网地址；已填局域网地址时保留原地址且取消不截断短码框', (tester) async {
      debugPairScanner = (_) async => (address: 'http://127.0.0.1:3001', code: '0123456789abcdef0123456789abcdef');
      addTearDown(() => debugPairScanner = null);

      final opened = await openServers(tester);
      final api = opened.workspace.api;
      api.extra = (method, path, body) => switch ((method, path)) {
        ('POST', '/servers') => {
          'id': 'r9',
          'pairing': {'check': '6319', 'expiresAt': DateTime(2100).millisecondsSinceEpoch, 'by': 'lan-box'},
        },
        ('GET', '/servers/r9') => {
          'id': 'r9',
          'name': 'lan-box',
          'url': 'http://192.168.31.18:3001/',
          'state': 'pairing',
          'pairing': {'check': '6319', 'expiresAt': DateTime(2100).millisecondsSinceEpoch, 'by': 'lan-box'},
        },
        ('DELETE', '/servers/r9/pairing') => <String, Object?>{},
        _ => null,
      };

      await tester.tap(find.bySemanticsLabel(RegExp(r'^添加服务器')));
      await tester.pumpAndSettle();

      // 1. 網址空白時掃到 127.0.0.1：不送出 POST /servers，提示輸入局域網地址。
      await tester.ensureVisible(find.text('扫描二维码'));
      await tester.tap(find.text('扫描二维码'));
      await tester.pumpAndSettle();
      expect(find.text(scannedLoopbackNeedsLanMessage), findsOneWidget);
      expect(api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/servers'), isEmpty);

      // 2. 已填局域網地址 192.168.31.18:3001 再掃到 127.0.0.1：保留局域網地址送出中轉配對。
      final urlEditable = find.descendant(of: find.bySemanticsLabel('网址'), matching: find.byType(EditableText));
      await tester.enterText(urlEditable, '192.168.31.18:3001');
      await tester.pump();
      await tester.ensureVisible(find.text('扫描二维码'));
      await tester.tap(find.text('扫描二维码'));
      await tester.pump();
      await tester.pump();
      final post = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/servers').single;
      expect(post.$3, {'url': 'http://192.168.31.18:3001', 'code': '0123456789abcdef0123456789abcdef'});
      expect(find.bySemanticsLabel('核对数字 6319'), findsOneWidget);

      // 3. 點擊「取消 / 修改地址」回到表單，再切換至「此设备直连」掃碼並取消，短碼輸入框維持乾淨不殘留 32 位 hex。
      await tester.tap(find.text('取消 / 修改地址'));
      await tester.pumpAndSettle();
      await tapText(tester, '此设备直连');
      await tester.ensureVisible(find.text('扫描二维码'));
      await tester.tap(find.text('扫描二维码'));
      await tester.pump();
      expect(find.byType(PairPhone), findsOneWidget);
      expect(find.text('正在连接 http://192.168.31.18:3001 …'), findsOneWidget);
      await tester.tap(find.text('取消 / 修改地址'));
      await tester.pumpAndSettle();
      expect(find.byType(PairPhone), findsNothing);
      final codeEditable = tester.widget<EditableText>(
        find.descendant(of: find.bySemanticsLabel('配对码'), matching: find.byType(EditableText)),
      );
      expect(codeEditable.controller.text, isEmpty);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('点击已保存的非当前服务器弹出切换确认，点「管理凭据」进入凭据详情（不提供连接或断开按钮）', (tester) async {
      final opened = await openSavedServers(tester, others: const [nas]);
      await tapText(tester, '构建机');
      expect(find.text('切换服务器'), findsOneWidget);
      expect(find.text('切换到「构建机」？'), findsOneWidget);
      expect(find.text('已保存，尚未选择'), findsOneWidget);
      expect(find.textContaining('当前设备将断开「本机」及其中转连接'), findsOneWidget);
      expect(find.text('确认切换'), findsOneWidget);
      expect(find.text('管理凭据'), findsOneWidget);
      expect(find.text('断开连接'), findsNothing);
      expect(find.text('连接'), findsNothing);
      expect(find.textContaining('请从左侧栏切换服务器'), findsNothing);
      expect(opened.workspace.directs, isEmpty);

      await tapText(tester, '管理凭据');
      expect(find.text('已保存，尚未选择'), findsOneWidget);
      expect(find.text('此处管理保存在当前设备的登录凭据。确认切换后将断开当前工作区，再连接所选服务器。'), findsOneWidget);
      expect(find.text('切换到此服务器'), findsOneWidget);
      expect(find.text('重新登录'), findsOneWidget);
      expect(find.text('断开连接'), findsNothing);
      expect(find.text('连接'), findsNothing);
      expect(find.textContaining('请从左侧栏切换服务器'), findsNothing);
    });

    testWidgets('A3：showSettings 帶入已保存但非當前連線的直連伺服器 ID 時，直接開啟該台直連伺服器的詳情頁', (tester) async {
      final servers = Servers(
        MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1'), nas]),
      );
      await servers.load();
      final workspace = DirectWorkspace(servers);
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          _Opener(
            open: (context) => showSettings(
              context,
              workspace: workspace,
              prefs: Prefs.memory(),
              servers: servers,
              section: SectionId.servers,
              server: nas.id,
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('已保存，尚未选择'), findsOneWidget);
      expect(find.text('此处管理保存在当前设备的登录凭据。确认切换后将断开当前工作区，再连接所选服务器。'), findsOneWidget);
      expect(find.text('切换到此服务器'), findsOneWidget);
      expect(find.text('重新登录'), findsOneWidget);
      expect(find.textContaining('请从左侧栏切换服务器'), findsNothing);
    });

    testWidgets('A3：根伺服器離線時，開啟「服务器与连接」（section: SectionId.servers）仍立即可管理已保存直連伺服器', (tester) async {
      final servers = Servers(
        MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1'), nas]),
      );
      await servers.load();
      final workspace = DirectWorkspace(servers);
      workspace.space
        ..loaded = false
        ..link = Link.offline
        ..linkReason = '连接超时';
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          _Opener(
            open: (context) => showSettings(
              context,
              workspace: workspace,
              prefs: Prefs.memory(),
              servers: servers,
              section: SectionId.servers,
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('当前无法连接'), findsOneWidget);
      expect(find.text('直接连接服务器'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp(r'^构建机，直连，')), findsOneWidget);
      expect(find.text('添加服务器'), findsNothing);
    });

    testWidgets('当前服务器登录失效且为手动路径时，详情页状态维持「已保存，尚未选择」', (tester) async {
      final servers = Servers(
        MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
      );
      await servers.load();
      final workspace = DirectWorkspace(servers);
      workspace.space.link = Link.denied;
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          _Opener(
            open: (context) => showSettings(context, workspace: workspace, prefs: Prefs.memory(), servers: servers),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      await tapText(tester, '服务器与连接');
      expect(find.text('登录已失效，点击重新登录'), findsOneWidget);
      await tapText(tester, '登录已失效，点击重新登录');
      expect(find.text('已保存，尚未选择'), findsOneWidget);
      expect(find.text('重新登录'), findsOneWidget);
    });
  });
}
