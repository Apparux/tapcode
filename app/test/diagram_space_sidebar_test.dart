import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show GlobalMaterialLocalizations, MaterialApp, ThemeData;
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/logic/servers.dart';
import 'package:tap_code/logic/session_order.dart' show NavSort;
import 'package:tap_code/pages/session/session_screen.dart'
    show SessionScreen, SessionSpaceSnapshot, debugSessionSpaceDeepCaptureCount;
import 'package:tap_code/pages/session/topbar.dart' show MenuButton;
import 'package:tap_code/pages/sidebar.dart' show Sidebar;
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/plugins/diagrams/mermaid.dart'
    show MermaidFigure, debugMermaidRenderCount, debugResetMermaidSceneCache;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart' show BlockFenceScope;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show wrap;
import 'pages_fakes.dart';

/// 同時具備本機空間與遠端中轉空間的測試工作區，用於驗證遠端會話對 `localSpace` 欄位變更的刷新。
class _RelayWorkspace extends Workspace {
  _RelayWorkspace({required List<Session> remoteSessions})
    : local = PagesSpace(PagesApi({})),
      remoteSpace = _RelayedPagesSpace(PagesApi({})),
      super(Servers(MemoryStore())) {
    local
      ..projects = [
        Project.fromJson({'id': 'lp1', 'name': 'local-app', 'path': '/workspace/local-app'}),
      ]
      ..capabilities = {'batch': true, 'kernelPool': true}
      ..sessions = const []
      ..loaded = true;
    remoteSpace
      ..projects = [
        Project.fromJson({'id': 'rp1', 'name': 'remote-app', 'path': '/workspace/remote-app', 'server': 'r1'}),
      ]
      ..capabilities = {'batch': true, 'kernelPool': true}
      ..remote = const RemoteServer(id: 'r1', name: '远端主机', url: 'http://remote.example', state: 'connected')
      ..sessions = remoteSessions
      ..loaded = true;
    local.addListener(notifyListeners);
    remoteSpace.addListener(notifyListeners);
  }

  final PagesSpace local;
  final _RelayedPagesSpace remoteSpace;

  @override
  List<ServerSpace> get spaces => [local, remoteSpace];

  @override
  List<ServerSpace> get groups => [remoteSpace];

  @override
  bool get settled => local.settled && remoteSpace.settled;

  @override
  List<Project> get projects => [...local.projects, ...remoteSpace.projects];
}

class _RelayedPagesSpace extends PagesSpace {
  _RelayedPagesSpace(super.fake);

  @override
  String? get relay => 'r1';

  @override
  String? get group => 'r1';
}

void main() {
  group('Mermaid 未闭合围栏与静止回退', () {
    testWidgets('缺少结尾围栏但已静止：正常绘制图表，不再停在生成中', (tester) async {
      await phone1x(tester);
      await tester.pumpWidget(
        wrap(
          const Center(
            child: BlockFenceScope(
              unclosed: true,
              tools: true,
              child: MermaidFigure(source: 'flowchart TD\n  A[开始] --> B[结束]\n', dark: false, size: 16),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      expect(find.text('正在生成图表…'), findsOneWidget);

      await tester.pump(const Duration(seconds: 2));
      expect(find.text('正在生成图表…'), findsNothing);
      expect(find.text('更新中…'), findsNothing);
      expect(find.bySemanticsLabel('放大看图'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('仍在逐段输出：中途半截语法不闪错误、不逐段重算，闭合后立即绘制', (tester) async {
      await phone1x(tester);
      debugResetMermaidSceneCache();
      const chunks = [
        'flowchart TD\n',
        'flowchart TD\n  A[开始',
        'flowchart TD\n  A[开始] -->',
        'flowchart TD\n  A[开始] --> B[处',
        'flowchart TD\n  A[开始] --> B[处理]\n  B -->',
        'flowchart TD\n  A[开始] --> B[处理]\n  B --> C[完',
      ];
      for (final chunk in chunks) {
        await tester.pumpWidget(
          wrap(
            Center(
              child: BlockFenceScope(
                unclosed: true,
                tools: true,
                child: MermaidFigure(source: chunk, dark: false, size: 16),
              ),
            ),
            Brightness.light,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('正在生成图表…'), findsOneWidget);
        expect(find.text('写法有误，先显示原文'), findsNothing);
        expect(find.bySemanticsLabel('放大看图'), findsNothing);
        expect(debugMermaidRenderCount, 0);
      }

      // 結尾圍欄抵達（unclosed 轉為 false）：不需再等靜止計時，當幀直接出圖且只解析 1 次。
      await tester.pumpWidget(
        wrap(
          const Center(
            child: BlockFenceScope(
              unclosed: false,
              tools: true,
              child: MermaidFigure(source: 'flowchart TD\n  A[开始] --> B[处理]\n  B --> C[完成]\n', dark: false, size: 16),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      expect(find.text('正在生成图表…'), findsNothing);
      expect(find.bySemanticsLabel('放大看图'), findsOneWidget);
      expect(debugMermaidRenderCount, 1);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('缺少结尾围栏且已静止但语法有误：静止后显示错误卡片与原始码', (tester) async {
      await phone1x(tester);
      const broken = 'flowchart TD\n  A[开始 --> \n';
      await tester.pumpWidget(
        wrap(
          const Center(
            child: BlockFenceScope(
              unclosed: true,
              tools: true,
              child: MermaidFigure(source: broken, dark: false, size: 16),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      expect(find.text('正在生成图表…'), findsOneWidget);
      expect(find.text('写法有误，先显示原文'), findsNothing);

      await tester.pump(const Duration(seconds: 2));
      expect(find.text('正在生成图表…'), findsNothing);
      expect(find.text('写法有误，先显示原文'), findsOneWidget);
      expect(find.text(broken), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('空间能力与资讯更新刷新闲置会话页', () {
    testWidgets('无关通知与仅输出时间推进重画 0 次；capabilities、info、remote、agents、shells、project 更新各重画 1 次', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final s1 = pagesSession('s1', {'topic': '会话一'});
      final s2 = pagesSession('s2', {'topic': '会话二'});
      final workspace = PagesWorkspace(PagesApi({}), sessions: [s1, s2]);
      final prefs = Prefs.memory()..lastSession = 's1';
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: false,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: WorkspacePage(workspace: workspace, prefs: prefs),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(SessionScreen), findsOneWidget);

      var built = 0;
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.widget is SessionScreen) built++;
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      Future<int> measure(void Function() mutate) async {
        final before = built;
        mutate();
        await tester.pump();
        return built - before;
      }

      // 1. 空通知：重畫 0 次。
      expect(
        await measure(() {
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        0,
      );

      // 2. 本會話與其他會話僅 lastOutputAt 推進（20Hz 背景輸出）或無關會話改標題：重畫 0 次。
      expect(
        await measure(() {
          workspace.put([
            s1.withOutput(pagesNow - 1000),
            pagesSession('s2', {
              'topic': '另一个不相关标题',
              'activity': {'lastOutputAt': pagesNow - 500},
            }),
          ]);
        }),
        0,
      );

      // 3. capabilities 更新：重畫 1 次。
      expect(
        await measure(() {
          workspace.space.capabilities = {
            ...workspace.space.capabilities,
            'sessionContextWindow': true,
            'screenKeys': true,
          };
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        1,
      );

      // 4. info 更新：重畫 1 次。
      expect(
        await measure(() {
          workspace.space.info = const BackendInfo(backendId: 'local', version: '1.2.0', host: 'workstation');
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        1,
      );

      // 5. infoError 更新：重畫 1 次。
      expect(
        await measure(() {
          workspace.space.infoError = '暂时无法读取内核信息';
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        1,
      );

      // 6. remote 更新：重畫 1 次。
      expect(
        await measure(() {
          workspace.space.remote = const RemoteServer(
            id: 'local',
            name: '主机甲',
            url: 'http://host-a.example',
            state: 'connected',
          );
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        1,
      );

      // 7. agents 更新：重畫 1 次。
      expect(
        await measure(() {
          workspace.space.agents = [
            ...workspace.space.agents,
            {'id': 'agy', 'name': 'Antigravity', 'available': true},
          ];
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        1,
      );

      // 8. 附屬終端 shells 更新：重畫 1 次。
      expect(
        await measure(() {
          workspace.space.shells = {
            'sh1': pagesSession('sh1', {'agent': 'shell', 'parent': 's1'}),
          };
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        1,
      );

      // 9. 所屬項目資訊更新：重畫 1 次。
      expect(
        await measure(() {
          workspace.space.projects = [
            Project.fromJson({'id': 'p1', 'name': 'web-app-renamed', 'path': '/workspace/web-app-v2'}),
          ];
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        1,
      );

      // 10. server 與 link 更新：各重畫 1 次。
      expect(
        await measure(() {
          workspace.space.server = const Server(id: 'local', name: '开发主机', address: 'http://fake', token: 't');
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        1,
      );
      expect(
        await measure(() {
          workspace.space.link = Link.online;
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        1,
      );

      // 11. capabilities 換成含新鍵的新 Map 重畫 1 次；換成內容完全相同的新 Map 重畫 0 次。
      expect(
        await measure(() {
          workspace.space.capabilities = {...workspace.space.capabilities, 'gitTags': true};
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        1,
      );
      expect(
        await measure(() {
          workspace.space.capabilities = {...workspace.space.capabilities};
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.space.notifyListeners();
        }),
        0,
      );

      // 12. 派出的子會話更新：重畫 1 次。
      expect(
        await measure(() {
          workspace.put([
            ...workspace.space.sessions,
            pagesSession('child-1', {'origin': 's1', 'parent': 's1', 'topic': '子任务'}),
          ]);
        }),
        1,
      );

      debugOnRebuildDirtyWidget = null;
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('远端共享会话：localSpace 的 capabilities、info、remote 与所属本机项目更新各重画 1 次', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final remoteSession = pagesSession('rs1', {
        'projectId': 'rp1',
        'server': 'r1',
        'ownerProjectId': 'lp1',
        'poolShareId': 'share-1',
        'poolReplicaId': 'rep-1',
      });
      final workspace = _RelayWorkspace(remoteSessions: [remoteSession]);
      final prefs = Prefs.memory()..lastSession = 'rs1';
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: false,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: WorkspacePage(workspace: workspace, prefs: prefs),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(SessionScreen), findsOneWidget);

      var built = 0;
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.widget is SessionScreen) built++;
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      Future<int> measure(void Function() mutate) async {
        final before = built;
        mutate();
        await tester.pump();
        return built - before;
      }

      // localSpace 空通知：重畫 0 次。
      expect(
        await measure(() {
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.local.notifyListeners();
        }),
        0,
      );

      // localSpace.capabilities 更新（例如 kernelPoolSourceCheckout 開啟）：重畫 1 次。
      expect(
        await measure(() {
          workspace.local.capabilities = {...workspace.local.capabilities, 'kernelPoolSourceCheckout': true};
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.local.notifyListeners();
        }),
        1,
      );

      // localSpace.info 更新：重畫 1 次。
      expect(
        await measure(() {
          workspace.local.info = const BackendInfo(backendId: 'local-b', version: '1.3.0');
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.local.notifyListeners();
        }),
        1,
      );

      // localSpace.remote 更新：重畫 1 次。
      expect(
        await measure(() {
          workspace.local.remote = const RemoteServer(
            id: 'local-b',
            name: '本机节点',
            url: 'http://127.0.0.1:3001',
            state: 'connected',
          );
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.local.notifyListeners();
        }),
        1,
      );

      // localSpace 上 ownerProjectId 對應的專案路徑更新：重畫 1 次。
      expect(
        await measure(() {
          workspace.local.projects = [
            Project.fromJson({'id': 'lp1', 'name': 'local-app', 'path': '/workspace/local-app-moved'}),
          ];
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          workspace.local.notifyListeners();
        }),
        1,
      );

      debugOnRebuildDirtyWidget = null;
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
    });

    test('同一份 /info、capabilities 与 agents 在多次通知及多分页间只做一次深层快照', () {
      final agentsJson = <Map<String, dynamic>>[
        for (var a = 0; a < 8; a++)
          {
            'id': 'cli_$a',
            'name': 'CLI $a',
            'available': true,
            'models': [
              for (var m = 0; m < 30; m++) {'id': 'm_${a}_$m', 'name': 'Model $a-$m', 'contextWindow': 200000},
            ],
          },
      ];
      final capabilities = <String, dynamic>{'sessionContextWindow': true, 'screenKeys': true, 'gitTags': true};
      final info = BackendInfo.fromJson({
        'backendId': 'memo-host',
        'version': '1.4.0',
        'agents': agentsJson,
        'capabilities': capabilities,
      });
      final space = PagesSpace(PagesApi({}))
        ..server = Server.fromJson({'id': 'memo-srv', 'name': '本机', 'address': 'http://fake', 'token': 't'})
        ..projects = [
          Project.fromJson({'id': 'p1', 'name': 'web-app', 'path': '/workspace/web-app'}),
        ]
        ..agents = agentsJson
        ..capabilities = capabilities
        ..info = info
        ..sessions = [for (var i = 0; i < 20; i++) pagesSession('s$i')]
        ..loaded = true;

      debugSessionSpaceDeepCaptureCount = 0;
      // 初次建立：capabilities、info、agents、server 各做 1 次深層快照（共 4 次，remote 為 null）。
      final first = [for (var t = 0; t < 5; t++) SessionSpaceSnapshot.capture(space.sessions[t], space, space)];
      final initialCaptures = debugSessionSpaceDeepCaptureCount;
      expect(initialCaptures, 4);

      // 連續 50 次輸出通知、5 個分頁重複擷取：同一份 info／capabilities／agents 不得再次執行深層快照。
      for (var step = 0; step < 50; step++) {
        space.sessions = [
          for (var i = 0; i < space.sessions.length; i++)
            i == step % 20 ? space.sessions[i].withOutput(pagesNow + step) : space.sessions[i],
        ];
        for (var t = 0; t < 5; t++) {
          final snap = SessionSpaceSnapshot.capture(space.sessions[t], space, space);
          expect(snap, equals(first[t]));
        }
      }
      expect(debugSessionSpaceDeepCaptureCount, initialCaptures);

      // 即使另一個空間共用同一份 BackendInfo 實例，Expando 亦命中快取、不重複深拷貝該 info。
      final secondSpace = PagesSpace(PagesApi({}))
        ..projects = space.projects
        ..agents = agentsJson
        ..capabilities = capabilities
        ..info = info
        ..server = space.server
        ..sessions = space.sessions
        ..loaded = true;
      SessionSpaceSnapshot.capture(secondSpace.sessions.first, secondSpace, space);
      expect(debugSessionSpaceDeepCaptureCount, initialCaptures);

      // 換成全新的 BackendInfo 實例時，才對這份新 info 做 1 次深層快照；內容相同時快照相等仍成立。
      final clonedInfo = BackendInfo.fromJson({
        'backendId': 'memo-host',
        'version': '1.4.0',
        'agents': agentsJson,
        'capabilities': capabilities,
      });
      space.info = clonedInfo;
      final afterClone = [for (var t = 0; t < 5; t++) SessionSpaceSnapshot.capture(space.sessions[t], space, space)];
      expect(debugSessionSpaceDeepCaptureCount, initialCaptures + 1);
      for (var t = 0; t < 5; t++) {
        expect(afterClone[t], equals(first[t]));
      }
    });
  });

  group('手机抽屉收起期间侧栏快取与打开即时刷新', () {
    testWidgets('抽屉收着时 5 次无关通知不重建侧栏内部元件', (tester) async {
      await phone1x(tester);
      final sessions = [
        for (var i = 0; i < 20; i++) pagesSession('s$i', {'topic': '会话 $i'}),
      ];
      final workspace = PagesWorkspace(PagesApi({}), sessions: sessions);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: true,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: WorkspacePage(workspace: workspace, prefs: Prefs.memory()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      workspace.space.notifyListeners();
      await tester.pump();

      var inside = 0;
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.findAncestorWidgetOfExactType<Sidebar>() != null) inside++;
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      for (var i = 0; i < 5; i++) {
        // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
        workspace.space.notifyListeners();
        await tester.pump();
      }
      debugOnRebuildDirtyWidget = null;
      expect(inside, 0);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('抽屉收着时改变会话状态、未读、排序、深浅主题与界面缩放，打开抽屉立即显示最新内容', (tester) async {
      await phone1x(tester);
      final sessions = [
        pagesSession('s0', {
          'topic': '初始会话零',
          'seenAt': pagesNow - 20000,
          'activity': {'lastOutputAt': pagesNow - 30000},
        }),
        pagesSession('s1', {
          'topic': '初始会话一',
          'seenAt': pagesNow - 20000,
          'activity': {'lastOutputAt': pagesNow - 30000},
        }),
      ];
      final workspace = PagesWorkspace(PagesApi({}), sessions: sessions);
      final prefs = Prefs.memory()..lastSession = 's0';
      var brightness = Brightness.light;
      var uiSize = 13;
      var locale = const Locale('zh', 'SG');
      late StateSetter updateHost;

      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setHostState) {
            updateHost = setHostState;
            return MaterialApp(
              debugShowCheckedModeBanner: false,
              locale: locale,
              supportedLocales: const [Locale('zh', 'SG'), Locale('zh', 'CN'), Locale('en', 'US')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              theme: ThemeData(fontFamily: testSans),
              builder: (context, child) => UiScale(
                size: uiSize,
                touch: true,
                child: ViewPrefs.from(
                  prefs,
                  touch: true,
                  child: TapThemeScope(brightness: brightness, child: child!),
                ),
              ),
              home: WorkspacePage(workspace: workspace, prefs: prefs),
            );
          },
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      // 抽屜收著期間：s0 被 s2 接替成為新的選中會話、新增未讀會話、s1 變成等你批准、切換排序、深色、縮放與顯示／語言設定。
      workspace.put([
        pagesSession('s0', {
          'status': 'exited',
          'topic': '旧会话零',
          'seenAt': pagesNow - 20000,
          'activity': {'lastOutputAt': pagesNow - 30000},
        }),
        pagesSession('s2', {
          'replaces': 's0',
          'topic': '接替并选中的新会话',
          'seenAt': pagesNow - 20000,
          'activity': {'lastOutputAt': pagesNow - 1000},
        }),
        pagesSession('s1', {
          'topic': '收起期间进入待批准的会话',
          'cli': {'state': 'waiting', 'at': pagesNow - 500},
          'approval': {'id': 'ap-1', 'tool': 'Bash', 'summary': '执行检查', 'detail': 'echo ok', 'detailKind': 'command'},
          'pendingApprovalCount': 1,
          'activity': {'lastOutputAt': pagesNow - 500},
        }),
      ]);
      prefs.sidebarSort = NavSort.timeline;
      prefs.mascots = false;
      updateHost(() {
        brightness = Brightness.dark;
        uiSize = 16;
        locale = const Locale('zh', 'CN');
      });
      await tester.pump();

      // 打開手機抽屜：第一幀與展開完成後內容都必須是最新的。
      await tester.tap(find.byType(MenuButton));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final sidebarFinder = find.byType(Sidebar);
      expect(tester.widget<Sidebar>(sidebarFinder).activeId, 's2');
      final s2Title = find.descendant(of: sidebarFinder, matching: find.text('接替并选中的新会话'));
      final s1Title = find.descendant(of: sidebarFinder, matching: find.text('收起期间进入待批准的会话'));
      expect(s2Title, findsOneWidget);
      expect(s1Title, findsOneWidget);
      // 扁平時間線排序已生效：最新活動的 s1 排在 s2 上方。
      expect(tester.getTopLeft(s1Title).dy, lessThan(tester.getTopLeft(s2Title).dy));
      // 待批准狀態與事由已即時顯示。
      expect(find.descendant(of: sidebarFinder, matching: find.textContaining('执行检查')), findsOneWidget);
      final titleContext = tester.element(s2Title);
      expect(TapTheme.of(titleContext).dark, isTrue);
      expect(UiScale.scaleOf(titleContext), closeTo(16 / 13, 0.001));
      expect(ViewPrefs.mascotsOf(titleContext), isFalse);
      expect(Localizations.localeOf(titleContext), const Locale('zh', 'CN'));

      // 再次收起抽屜後，5 次無關通知依然維持 0 次內部元件重建。
      await tester.tap(find.descendant(of: sidebarFinder, matching: find.bySemanticsLabel('关闭会话列表')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      var closedAgainInside = 0;
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.findAncestorWidgetOfExactType<Sidebar>() != null) closedAgainInside++;
      };
      for (var i = 0; i < 5; i++) {
        // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
        workspace.space.notifyListeners();
        await tester.pump();
      }
      debugOnRebuildDirtyWidget = null;
      expect(closedAgainInside, 0);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
    });
  });
}
