// Mac 與桌面端貼上與拖放修正元件測試：
// 1. 工作區視窗失焦（AppLifecycleState.inactive）時 workspace.foreground 收到 false、拖放與開發預覽仍啟用、底部分支列不消失；
//    進入 hidden／paused 時立即停止 GitFeed、本機資源與今日花費訂閱，回到 resumed 時恢復；切到其他分頁時舊分頁的開發預覽隱藏。
// 2. 貼上或拖入資料夾時顯示「不支持上传文件夹」（不貼上資料夾名稱文字）；與檔案一起時上傳檔案並提示「已跳过文件夹（不支持上传文件夹）」，
//    會話頁的資料夾提示於 4 秒後自動收起。
// 3. 上傳進行中接著再貼上或拖入檔案時排入佇列依序上傳；單檔拋出非 ApiError 例外或帶讀取逾時錯誤時不中斷後續排隊批次。
// 4. 團隊頁（TeamScreen）支援貼上與拖放檔案上傳；退路挑到工作樹成員會話時記錄絕對路徑並畫出小膠囊，送給非工作樹統籌時保留絕對路徑。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/drop_zone.dart';
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/composer_pills.dart' show ComposerPill;
import 'package:tap_code/pages/session/dev_preview.dart' show DevViewer;
import 'package:tap_code/pages/session/drop_hint.dart' show DropUpload, SessionDrop;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/sidebar.dart' show Sidebar;
import 'package:tap_code/pages/team/team_page.dart' show TeamScreen;
import 'package:tap_code/pages/workspace.dart' show WorkspacePage;
import 'package:tap_code/platform/drop_files.dart';
import 'package:tap_code/platform/paste_files.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';
import 'package:tap_code/ui/web_frame.dart' show debugFrameBuilder;

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart' show PagesApi, PagesSpace;
import 'takeover_layout_test.dart' show TakeoverHarness;

const _dropChannel = MethodChannel('tap-code/drop');
const _pasteChannel = MethodChannel('tap-code/paste');

Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 40, 30), Paint()..color = const Color(0xff7c8cff));
  final image = await recorder.endRecording().toImage(40, 30);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> dropSent;
  Map<String, Object?>? pasteClip;

  setUpAll(() => HttpOverrides.global = null);

  setUp(() {
    DropFiles.reset();
    PasteFiles.reset();
    debugFrameBuilder = null;
    dropSent = [];
    pasteClip = null;
    messenger.setMockMethodCallHandler(_dropChannel, (call) async {
      dropSent.add(call);
      return null;
    });
    messenger.setMockMethodCallHandler(_pasteChannel, (call) async {
      return call.method == 'read' ? pasteClip : null;
    });
  });

  tearDown(() {
    debugFrameBuilder = null;
    messenger.setMockMethodCallHandler(_dropChannel, null);
    messenger.setMockMethodCallHandler(_pasteChannel, null);
    DropFiles.reset();
    PasteFiles.reset();
  });

  Future<void> nativeDrop(WidgetTester tester, String method, [Object? arguments]) async {
    await messenger.handlePlatformMessage(
      'tap-code/drop',
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)),
      (_) {},
    );
    await tester.pump();
  }

  DropZones? lastZones() => DropZones.fromMap(dropSent.lastWhere((call) => call.method == 'zones').arguments as Map?);

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
  }

  void restoreResumedLifecycle(WidgetTester tester) {
    final current = WidgetsBinding.instance.lifecycleState;
    switch (current) {
      case AppLifecycleState.paused:
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      case AppLifecycleState.hidden:
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      case AppLifecycleState.inactive || AppLifecycleState.detached:
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      case AppLifecycleState.resumed || null:
        break;
    }
  }

  testWidgets('生命週期：inactive 時 foreground 為 false、拖放與預覽仍啟用；hidden／paused 停止訂閱；切分頁隱藏舊預覽；資料夾提示 4 秒收起', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(() => restoreResumedLifecycle(tester));
    debugFrameBuilder = (_) => const SizedBox.expand();
    final png = (await tester.runAsync(_png))!;
    final harness = await TakeoverHarness.start(tester);
    harness.api.answer = (method, path) {
      if (path == '/sessions/s1/git' || path == '/sessions/s2/git') {
        return {'repo': true, 'branch': 'main', 'added': 3, 'deleted': 1, 'files': const <Object>[]};
      }
      if (method == 'POST' && path.startsWith('/ports/')) {
        return {'url': 'https://tap-preview.example/__tap/enter?ticket=t1&next=%2F', 'path': '/'};
      }
      return null;
    };
    final session1 = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '会话甲',
      'name': '会话甲',
      'agent': 'claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 1},
      'ports': [
        {'port': 5173, 'pid': 10, 'command': 'node'},
      ],
    });
    final session2 = Session.fromJson({
      'id': 's2',
      'projectId': 'p1',
      'title': '会话乙',
      'name': '会话乙',
      'agent': 'claude',
      'createdAt': 2,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 2},
    });
    final trackingSpace = _TrackingSpace(harness.space.server, harness.api)
      ..projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')]
      ..sessions = [session1, session2]
      ..loaded = true;
    final workspace = _HarnessWorkspace(trackingSpace);
    final prefs = Prefs.memory({'swipeHinted': true, 'lastSession': 's1'});
    try {
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: false,
            size: 14,
            child: ViewPrefs(
              data: const ViewPrefsData(uiSize: 14, chatSize: 14, enterSends: false, keybar: false, mascots: false),
              child: TapThemeScope(brightness: Brightness.light, child: child!),
            ),
          ),
          home: WorkspacePage(workspace: workspace, prefs: prefs),
        ),
      );
      await harness.waitForControl(tester, true);
      await tester.pump(const Duration(seconds: 2));
      await settle(tester);

      expect(DropFiles.receiver, isNotNull);
      expect(find.text('main'), findsOneWidget);
      expect(trackingSpace.gitFollows, contains('s1'));
      final initialMachine = trackingSpace.machineWatches;
      final initialUsage = trackingSpace.usageWatches;
      expect(initialMachine, greaterThanOrEqualTo(1));
      expect(initialUsage, 1);

      // 打開狀態列上的 :5173 開發伺服器預覽。
      await tester.tap(find.text(':5173'));
      await tester.pump();
      await settle(tester);
      expect(tester.widget<DevViewer>(find.byType(DevViewer)).hidden, isFalse);

      // 1. 模擬從 Finder 點選檔案準備拖入：引擎進入 AppLifecycleState.inactive。
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // workspace.foreground 收到 active: false（系統通知仍會推送），但拖放、開發預覽與狀態列訂閱維持啟用。
      expect(workspace.foregroundCalls, isNotEmpty);
      expect(workspace.foregroundCalls.last, (active: false, viewing: 's1'));
      expect(DropFiles.receiver, isNotNull);
      expect(lastZones(), isNotNull);
      expect(find.text('main'), findsOneWidget);
      expect(trackingSpace.gitFollows, contains('s1'));
      expect(trackingSpace.machineWatches, initialMachine);
      expect(trackingSpace.usageWatches, initialUsage);
      expect(tester.widget<DevViewer>(find.byType(DevViewer)).hidden, isFalse);

      final area = tester.getRect(find.byType(SessionScreen).first);
      final middle = area.center;
      await nativeDrop(tester, 'over', {'x': middle.dx, 'y': middle.dy});
      expect(find.text('松开即可加到输入框'), findsOneWidget);

      // 在 inactive 狀態下拖入一般檔案：成功上傳並加入輸入框。
      await nativeDrop(tester, 'drop', {
        'x': middle.dx,
        'y': middle.dy,
        'text': '',
        'files': [
          {'name': 'notes.log', 'type': 'text/plain', 'data': Uint8List.fromList('log'.codeUnits)},
        ],
      });
      await settle(tester);
      expect(harness.api.uploads.map((u) => u.name), ['notes.log']);
      expect(find.byType(ComposerPill), findsOneWidget);

      // 2. 拖入資料夾：顯示「不支持上传文件夹」，且 4 秒後自動收起。
      await nativeDrop(tester, 'drop', {
        'x': middle.dx,
        'y': middle.dy,
        'text': '',
        'files': [
          {'name': 'folder', 'type': '', 'directory': true},
        ],
      });
      await settle(tester);
      expect(find.text('不支持上传文件夹'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('不支持上传文件夹'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('不支持上传文件夹'), findsNothing);

      // 3. 資料夾與檔案一起拖入：上傳檔案並提示「已跳过文件夹（不支持上传文件夹）」，4 秒後自動收起。
      await nativeDrop(tester, 'drop', {
        'x': middle.dx,
        'y': middle.dy,
        'text': '',
        'files': [
          {'name': 'folder', 'type': '', 'directory': true},
          {'name': 'shot.png', 'type': 'image/png', 'data': png},
        ],
      });
      await settle(tester);
      expect(harness.api.uploads.map((u) => u.name), ['notes.log', 'shot.png']);
      expect(find.byType(ComposerPill), findsNWidgets(2));
      expect(find.text('已跳过文件夹（不支持上传文件夹）'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('已跳过文件夹（不支持上传文件夹）'), findsNothing);

      // 4. 進入 hidden 與 paused 時（即使引擎停止排程畫面）：立即停止會話頁的 GitFeed、本機資源與今日花費訂閱。
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(trackingSpace.gitFollows, isNot(contains('s1')));
      expect(trackingSpace.machineWatches, initialMachine - 1);
      expect(trackingSpace.usageWatches, 0);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      expect(trackingSpace.gitFollows, isNot(contains('s1')));
      expect(trackingSpace.machineWatches, initialMachine - 1);
      expect(trackingSpace.usageWatches, 0);

      // 依合法生命週期順序（paused -> hidden -> inactive -> resumed）回到前景：恢復訂閱，且 workspace.foreground 收到 active: true。
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(workspace.foregroundCalls.last, (active: true, viewing: 's1'));
      expect(trackingSpace.gitFollows, contains('s1'));
      expect(trackingSpace.machineWatches, initialMachine);
      expect(trackingSpace.usageWatches, initialUsage);

      // 5. 切換到另一個會話分頁 s2：保留在 Offstage 的 s1 開發預覽 hidden 變為 true。
      await tester.tap(find.descendant(of: find.byType(Sidebar), matching: find.bySemanticsLabel('会话乙')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      final viewers = tester.widgetList<DevViewer>(find.byType(DevViewer, skipOffstage: false)).toList();
      expect(viewers, hasLength(1));
      expect(viewers.single.hidden, isTrue);
    } finally {
      restoreResumedLifecycle(tester);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 12));
      trackingSpace.dispose();
      await harness.close(tester);
    }
  });

  testWidgets('會話輸入卡貼上資料夾提示 4 秒收起；連續貼上與非 ApiError 例外、檔案承諾逾時皆不中斷上傳佇列', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final png = (await tester.runAsync(_png))!;
    final harness = await TakeoverHarness.start(tester);
    try {
      await tester.pumpWidget(harness.app(touch: false));
      await harness.waitForControl(tester, true);
      await tester.tap(harness.field);
      await tester.pump();

      Future<void> triggerPaste() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
      }

      // 1. 只貼資料夾：不貼檔名文字，顯示「不支持上传文件夹」，4 秒後自動收起。
      pasteClip = {
        'text': 'docs',
        'types': ['public.file-url', 'public.utf8-plain-text'],
        'files': [
          {'name': 'docs', 'type': '', 'directory': true},
        ],
      };
      await triggerPaste();
      await settle(tester);
      expect(harness.api.uploads, isEmpty);
      expect(harness.composer(tester).controller.text, isEmpty);
      expect(find.text('不支持上传文件夹'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('不支持上传文件夹'), findsNothing);

      // 2. 資料夾與檔案一起貼：檔案上傳成小膠囊，提示「已跳过文件夹（不支持上传文件夹）」，4 秒後自動收起。
      pasteClip = {
        'text': 'docs\rshot.png',
        'types': ['public.file-url', 'public.utf8-plain-text'],
        'files': [
          {'name': 'docs', 'type': '', 'directory': true},
          {'name': 'shot.png', 'type': 'image/png', 'data': png},
        ],
      };
      await triggerPaste();
      await settle(tester);
      expect(harness.api.uploads.map((u) => u.name), ['shot.png']);
      expect(find.byType(ComposerPill), findsOneWidget);
      expect(find.text('已跳过文件夹（不支持上传文件夹）'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('已跳过文件夹（不支持上传文件夹）'), findsNothing);

      // 3. 拖放帶有檔案承諾逾時錯誤時：保留同批已讀好的檔案上傳，並顯示逾時項目的失敗提示。
      final middle = tester.getRect(find.byType(SessionScreen)).center;
      await nativeDrop(tester, 'drop', {
        'x': middle.dx,
        'y': middle.dy,
        'text': '',
        'files': [
          {'name': 'kept.png', 'type': 'image/png', 'data': png},
          {'name': 'promised.zip', 'type': '', 'error': '读取拖入的文件超时'},
        ],
      });
      await settle(tester);
      expect(harness.api.uploads.map((u) => u.name), ['shot.png', 'kept.png']);
      expect(find.byType(ComposerPill), findsNWidgets(2));
      expect(find.text('promised.zip：读取拖入的文件超时'), findsOneWidget);

      // 4. 單檔讀取拋出非 ApiError 例外時：不中斷佇列，後面排著的第二批檔案仍照常上傳完成。
      final dropWidget = tester.widget<SessionDrop>(find.byType(SessionDrop));
      final badBatch = <DropUpload>[
        (
          name: 'broken.bin',
          type: 'application/octet-stream',
          isDirectory: false,
          read: () => Future<Uint8List>.error(StateError('读取中断')),
        ),
      ];
      final nextBatch = <DropUpload>[(name: 'after.png', type: 'image/png', isDirectory: false, read: () async => png)];
      dropWidget.onFiles(badBatch);
      dropWidget.onFiles(nextBatch);
      await settle(tester);
      expect(harness.api.uploads.map((u) => u.name), ['shot.png', 'kept.png', 'after.png']);
      expect(find.byType(ComposerPill), findsNWidgets(3));
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 6));
      await harness.close(tester);
    }
  });

  testWidgets('團隊頁（TeamScreen）：支援貼上與拖放檔案上傳；退路挑到工作樹成員時記絕對路徑且送給非工作樹統籌不改回相對路徑', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final png = (await tester.runAsync(_png))!;
    // 統籌處於 standby（useWorktree: false），專案尚無非工作樹會話，唯一執行中的成員在獨立工作樹（useWorktree: true）。
    final api = _TeamUploadApi(worktreeOnly: true);
    final space = PagesSpace(api)
      ..projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')]
      ..sessions = [
        Session.fromJson({
          'id': 's_fe_wt',
          'projectId': 'p1',
          'title': '前端工作树成员',
          'agent': 'claude',
          'worktree': {'name': 'team-fe', 'path': '/srv/web-app/.tap-code/worktrees/team-fe', 'branch': 'tap/team-fe'},
          'createdAt': 1,
          'status': 'running',
        }),
      ];
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: false,
          size: 14,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: TeamScreen(teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
      ),
    );
    await settle(tester);
    expect(find.byType(Composer), findsOneWidget);
    expect(DropFiles.receiver, isNotNull);

    // 1. 貼上檔案（Ctrl+V）：聚焦團隊頁輸入框後貼上圖片，退回工作樹成員上傳，草稿記為絕對路徑並仍畫出小膠囊。
    final field = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));
    await tester.tap(field);
    await tester.pump();
    pasteClip = {
      'text': '',
      'types': ['public.png'],
      'files': [
        {'name': 'pasted.png', 'type': 'image/png', 'data': png},
      ],
    };
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await settle(tester);

    const expectedWtPath = '/srv/web-app/.tap-code/worktrees/team-fe/.tap-code/uploads/pasted-1a2b3c.png';
    expect(api.uploadedSessions, ['s_fe_wt']);
    expect(api.uploadedNames, ['pasted.png']);
    final composer = tester.widget<Composer>(find.byType(Composer));
    expect(composer.controller.text, '@$expectedWtPath ');
    expect(find.byType(ComposerPill), findsOneWidget);

    // 2. 拖放資料夾加檔案：上傳檔案並提示「已跳过文件夹（不支持上传文件夹）」。
    final middle = const Offset(640, 500);
    await nativeDrop(tester, 'drop', {
      'x': middle.dx,
      'y': middle.dy,
      'text': '',
      'files': [
        {'name': 'folder', 'type': '', 'directory': true},
        {'name': 'diagram.png', 'type': 'image/png', 'data': png},
      ],
    });
    await settle(tester);
    expect(api.uploadedNames, ['pasted.png', 'diagram.png']);
    expect(find.byType(ComposerPill), findsNWidgets(2));
    expect(find.text('已跳过文件夹（不支持上传文件夹）'), findsOneWidget);

    // 3. 送出給非工作樹的統籌：上傳檔案位於成員工作樹內，送給統籌時保留絕對路徑（不改寫成統籌讀不到的相對路徑）。
    await tester.tap(find.bySemanticsLabel('发送'));
    await settle(tester);
    final sentMessages = api.sent('POST', '/teams/team_1/messages');
    expect(sentMessages, hasLength(1));
    final sentText = (sentMessages.single.$3! as Map)['text'] as String;
    expect(sentText, contains('@$expectedWtPath'));
    expect(sentText, isNot(contains('@.tap-code/uploads/pasted-1a2b3c.png')));

    // 清理 Toast 計時器。
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  });
}

class _TrackingSpace extends ServerSpace {
  _TrackingSpace(super.server, this._api);

  final Api _api;
  final gitFollows = <String>{};
  var machineWatches = 0;
  var usageWatches = 0;

  @override
  Api get api => _api;

  @override
  void send(Map<String, Object?> message) {
    if (message['git'] == true && message['id'] is String) {
      final id = message['id']! as String;
      if (message['type'] == 'follow') {
        gitFollows.add(id);
      } else if (message['type'] == 'unfollow') {
        gitFollows.remove(id);
      }
    }
  }

  @override
  VoidCallback watchMachine() {
    machineWatches += 1;
    var stopped = false;
    return () {
      if (stopped) return;
      stopped = true;
      machineWatches -= 1;
    };
  }

  @override
  VoidCallback watchUsage() {
    usageWatches += 1;
    var stopped = false;
    return () {
      if (stopped) return;
      stopped = true;
      usageWatches -= 1;
    };
  }
}

class _HarnessWorkspace extends Workspace {
  _HarnessWorkspace(this.space) : super(Servers(MemoryStore())) {
    space.addListener(notifyListeners);
  }

  final ServerSpace space;
  final foregroundCalls = <({bool active, String? viewing})>[];

  @override
  List<ServerSpace> get spaces => [space];

  @override
  bool get settled => true;

  @override
  List<Project> get projects => space.projects;

  @override
  void foreground(bool active, {String? viewing}) {
    foregroundCalls.add((active: active, viewing: viewing));
  }
}

class _TeamUploadApi extends PagesApi {
  _TeamUploadApi({this.worktreeOnly = false})
    : super({
        'GET /teams/team_1': (_, _) => {
          'id': 'team_1',
          'name': '桌面客户端组',
          'projectId': 'p1',
          'autoWorktree': worktreeOnly,
          'idleSleepMinutes': 10,
          'status': 'active',
          'createdAt': 1,
          'updatedAt': 1,
          'lastSeq': 0,
          'stats': {'totalTasks': 0, 'doneTasks': 0, 'runningMembers': 1, 'waitingApprovals': 0, 'blockedTasks': 0},
          'members': [
            {
              'sessionId': 'pending:leader',
              'displayName': '统筹',
              'role': 'leader',
              'useWorktree': false,
              'sortOrder': 0,
              'agent': 'claude',
              'status': 'standby',
              'liveState': 'standby',
              'pendingApprovals': 0,
              'queueLength': 0,
            },
            if (worktreeOnly)
              {
                'sessionId': 's_fe_wt',
                'displayName': '前端',
                'role': 'member',
                'useWorktree': true,
                'worktreeName': 'team-fe',
                'sortOrder': 1,
                'agent': 'claude',
                'status': 'running',
                'liveState': 'idle',
                'pendingApprovals': 0,
                'queueLength': 0,
              }
            else
              {
                'sessionId': 's_be',
                'displayName': '后端',
                'role': 'member',
                'useWorktree': false,
                'sortOrder': 1,
                'agent': 'claude',
                'status': 'running',
                'liveState': 'idle',
                'pendingApprovals': 0,
                'queueLength': 0,
              },
          ],
          'tasks': const <Object>[],
          'events': const <Object>[],
          'hasOlder': false,
          'hasMore': false,
        },
        'POST /teams/team_1/messages': (_, _) => {'targetName': '统筹', 'queued': false},
        'GET /projects/p1/git': (_, _) => {'repo': true, 'branch': 'main', 'added': 0, 'deleted': 0, 'files': const []},
      });

  final bool worktreeOnly;
  final uploadedSessions = <String>[];
  final uploadedNames = <String>[];

  @override
  Future<({String path, String relative})> uploadPaths(
    String session,
    String name,
    List<int> bytes, {
    String? type,
  }) async {
    uploadedSessions.add(session);
    uploadedNames.add(name);
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    final root = session == 's_fe_wt' ? '/srv/web-app/.tap-code/worktrees/team-fe' : '/srv/web-app';
    return (path: '$root/.tap-code/uploads/$stem-1a2b3c$ext', relative: '.tap-code/uploads/$stem-1a2b3c$ext');
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    if (path.endsWith('/preview')) {
      return jsonDecode(jsonEncode({'url': '/api/v1/preview-fake'})) as T;
    }
    return super.post<T>(path, body, wait);
  }
}
