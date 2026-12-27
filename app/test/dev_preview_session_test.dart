// 會話畫面裡的開發伺服器預覽與小入口（pages/session/session_screen.dart；web/src/SessionView.tsx 的 devPort、devHidden、
// devDocked、openFile 與 App.tsx 的 handles）：
// - 電腦：狀態列的 `:5173` 打開，會話區夠寬時停靠在對話右邊（560），「全屏预览」「停靠到右侧」來回換時框不重建；收起後狀態列
//   寫「返回预览」；好幾個連接埠時先冒出「预览开发服务器」那一層；拖左緣改寬度（存在偏好）。
// - 手機：「更多」的「预览开发服务器」打開全屏的預覽，「返回对话」收起後「更多」第一列是「返回预览」。
// - 回覆裡點檔案（预览文件）：相對路徑先問伺服器在哪；電腦在右側欄「文件」裡打開，手機推入預覽那一頁。
// - 搜尋面板的「复制当前输出」由開著的會話畫面做（SessionHandles.copy）；頂欄「⋯」的「设置」打開設定。
// 會話串流連不上（測試裡沒有後端），畫面照會話清單給的狀態畫。
import 'dart:convert';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/dev_preview.dart';
import 'package:tap_code/pages/session/files_panel.dart' show FilePreview;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/session_handles.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/ui/markdown.dart' show MarkdownView;
import 'package:tap_code/ui/resize_handle.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';
import 'package:tap_code/ui/web_frame.dart';

import 'dev_preview_test.dart' show created, frames, resetFrames;
import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'reconnect_test.dart' show FakeApi;

const _origin = 'https://preview-5173.example.com';

/// 假的後端：換票照 body 的路徑回帶票的網址；找檔案（locate）回子目錄裡的那一個；對話紀錄是一則提到 `page.html` 的回覆。
class _Api extends FakeApi {
  final bodies = <(String, Object?)>[];
  var tickets = 0;

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    bodies.add((path, body));
    if (path.startsWith('/ports/')) {
      tickets += 1;
      final next = (body as Map)['path'] as String;
      return jsonDecode(jsonEncode({'url': '$_origin/__tap/enter?ticket=t$tickets&next=%2F', 'path': next})) as T;
    }
    if (path == '/sessions/s1/locate') {
      return jsonDecode(jsonEncode({'path': '/srv/web-app/sub/page.html'})) as T;
    }
    return super.post<T>(path, body, wait);
  }
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
  }

  final _Api fake;

  @override
  Api get api => fake;
}

Session _session({List<int> ports = const [5173]}) => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '跑一下测试，看看哪里有问题',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
  'ports': [
    for (final (index, port) in ports.indexed)
      {'port': port, 'pid': 10 + index, 'command': index == 0 ? 'node' : 'python3'},
  ],
});

/// 一則回覆：提到 `page.html`（寫的時候 CLI 在子目錄 sub 裡）。
Object? _transcript(String method, String path) => path.startsWith('/sessions/s1/transcript')
    ? {
        'available': true,
        'agentSessionId': 'c1',
        'start': 0,
        'cursor': 2,
        'size': 2,
        'events': [
          {'kind': 'user', 'uuid': 'u1', 'at': 1000, 'text': '看一下页面'},
          {'kind': 'assistant', 'uuid': 'a1', 'cwd': '/srv/web-app/sub', 'at': 2000, 'text': '改好了：`page.html`'},
        ],
      }
    : null;

void _size(WidgetTester tester, {required bool touch}) {
  tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _screen(
  ServerSpace space,
  Session session, {
  required bool touch,
  required Prefs prefs,
  List<Object?>? settings,
  Brightness brightness = Brightness.light,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: touch,
    child: ViewPrefs(
      data: ViewPrefsData(
        uiSize: touch ? 13 : 14,
        chatSize: touch ? 14 : 15,
        enterSends: !touch,
        keybar: touch,
        mascots: false,
      ),
      child: TapThemeScope(
        brightness: brightness,
        child: DefaultTextStyle.merge(
          style: const TextStyle(fontFamily: testSans),
          child: child!,
        ),
      ),
    ),
  ),
  home: SessionScreen(
    session: session,
    space: space,
    now: 10,
    waiting: 0,
    visible: true,
    prefs: prefs,
    onMenu: touch ? () {} : null,
    onMissing: (_) {},
    onSettings: settings?.add,
  ),
);

Finder _label(String text) => find.bySemanticsLabel(text);

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
}

/// 點狀態列的「更多」：小框淡入（160ms）走完才有無障礙節點，多推幾格。
Future<void> _openMore(WidgetTester tester) async {
  await tester.tap(find.bySemanticsLabel(RegExp('^更多状态')));
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// 收尾：拆掉畫面，讓會話串流的計時（連線逾時、重連）走完。
Future<void> _finish(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 11));
}

void main() {
  setUp(() {
    resetFrames();
    SessionHandles.reset();
  });
  tearDown(() => debugFrameBuilder = null);

  testWidgets('電腦：狀態列的 :5173 打開，停靠在對話右邊（560）；全屏、停靠來回換框不重建；收起後狀態列寫「返回预览」；关闭预览拿掉', (tester) async {
    _size(tester, touch: false);
    final fake = _Api()..answer = _transcript;
    final prefs = Prefs.memory({'swipeHinted': true});
    await tester.pumpWidget(_screen(_Space(fake), _session(), touch: false, prefs: prefs));
    await _settle(tester);
    // devpreview-chip-desktop-light.txt：「▷ 动作」後面一顆品牌色的 `:5791`（26 高）。
    final chip = _label('预览开发服务器，端口 5173');
    expect(tester.getSize(chip).height * 14 / 13, moreOrLessEquals(26, epsilon: 0.1));
    await tester.tap(chip);
    await _settle(tester);
    // 停靠在會話區（頂欄以下）的右邊，到最下面。
    final viewer = find.byType(DevViewer);
    final docked = tester.getRect(viewer);
    expect(docked.left, moreOrLessEquals(1280 - 560, epsilon: 0.6));
    expect(docked.right, moreOrLessEquals(1280, epsilon: 0.1));
    expect(docked.bottom, moreOrLessEquals(860, epsilon: 0.1));
    expect(fake.bodies.where((item) => item.$1 == '/ports/5173/open'), hasLength(1));
    expect(created, 1);
    expect(frames.single.nested, isTrue);
    // 「更多」不放開發伺服器（電腦上在狀態列自己一顆）。ce6cf68 起電腦版的「更多」一直都在（目錄與檔案收進去），裡面不寫
    // 開發伺服器。
    expect(find.bySemanticsLabel(RegExp('^更多状态')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^更多状态.*开发服务器')), findsNothing);

    await tester.tap(_label('全屏预览'));
    await _settle(tester);
    expect(tester.getRect(viewer), rectMoreOrLessEquals(const Rect.fromLTWH(0, 0, 1280, 860), epsilon: 0.1));
    expect(prefs.previewDock, isFalse);
    expect(created, 1, reason: '換到全屏時框不重新建立');
    await tester.tap(_label('停靠到右侧'));
    await _settle(tester);
    expect(tester.getRect(viewer).left, moreOrLessEquals(720, epsilon: 0.6));
    expect(prefs.previewDock, isTrue);
    expect(created, 1, reason: '換回停靠時框不重新建立');

    // 拖左緣：往左拖 100 變寬 100，放手存進偏好。
    final handle = find.byWidgetPredicate((widget) => widget is ResizeHandle && widget.label == '调整预览宽度');
    final start = tester.getCenter(handle);
    final gesture = await tester.startGesture(start, kind: PointerDeviceKind.mouse);
    await gesture.moveBy(const Offset(-50, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(-50, 0));
    await tester.pump();
    await gesture.up();
    await _settle(tester);
    expect(prefs.previewWidth, 660);
    expect(tester.getRect(viewer).left, moreOrLessEquals(1280 - 660, epsilon: 0.6));

    await tester.tap(_label('收起预览'));
    await _settle(tester);
    expect(find.byType(DevViewer), findsNothing);
    expect(find.byType(DevViewer, skipOffstage: false), findsOneWidget);
    await tester.tap(_label('返回预览，端口 5173'));
    await _settle(tester);
    expect(find.byType(DevViewer), findsOneWidget);
    expect(created, 1);

    await tester.tap(_label('关闭预览'));
    await _settle(tester);
    expect(find.byType(DevViewer, skipOffstage: false), findsNothing);
    expect(_label('预览开发服务器，端口 5173'), findsOneWidget);
    await _finish(tester);
  });

  for (final brightness in lightOnly) {
    testWidgets('截圖：電腦上停靠在對話右邊，狀態列的 :5173（${brightness.name}）', (tester) async {
      _size(tester, touch: false);
      final fake = _Api()..answer = _transcript;
      await tester.pumpWidget(
        _screen(
          _Space(fake),
          _session(),
          touch: false,
          prefs: Prefs.memory({'swipeHinted': true}),
          brightness: brightness,
        ),
      );
      await _settle(tester);
      await tester.tap(_label('预览开发服务器，端口 5173'));
      await _settle(tester);
      // 會話區擠窄時正文仍縮進輸入卡外緣 16：泡泡與步驟的外緣跟輸入卡對齊。
      final text = tester.getRect(find.byType(MarkdownView).last);
      expect(text.left - tester.getRect(find.byType(Composer)).left, closeTo(16, 0.5));
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/dev_preview_session_desktop_${brightness.name}.png'),
      );
      await _finish(tester);
    });
  }

  testWidgets('電腦：會話區放不下 780 時全屏；Esc 關閉', (tester) async {
    tester.view.physicalSize = const Size(760, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final fake = _Api();
    await tester.pumpWidget(
      _screen(_Space(fake), _session(), touch: false, prefs: Prefs.memory({'swipeHinted': true})),
    );
    await _settle(tester);
    // 760 寬是手機版的排法：開發伺服器收在「更多」裡。
    await _openMore(tester);
    await tester.tap(_label('预览开发服务器 :5173'));
    await _settle(tester);
    expect(
      tester.getRect(find.byType(DevViewer)),
      rectMoreOrLessEquals(const Rect.fromLTWH(0, 0, 760, 860), epsilon: 0.1),
    );
    expect(_label('停靠到右侧'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _settle(tester);
    expect(find.byType(DevViewer, skipOffstage: false), findsNothing);
    await _finish(tester);
  });

  testWidgets('電腦：好幾個連接埠時狀態列寫「:5173 +1」，點了冒出「预览开发服务器」那一層，選了打開那一個', (tester) async {
    _size(tester, touch: false);
    final fake = _Api();
    await tester.pumpWidget(
      _screen(_Space(fake), _session(ports: [5173, 8080]), touch: false, prefs: Prefs.memory({'swipeHinted': true})),
    );
    await _settle(tester);
    expect(find.text(':5173 +1'), findsOneWidget);
    await tester.tap(_label('预览开发服务器，端口 5173、8080'));
    await _settle(tester);
    expect(find.text('预览开发服务器'), findsOneWidget);
    expect(find.text('其他端口…'), findsOneWidget);
    await tester.tap(_label(':8080'));
    await _settle(tester);
    expect(fake.bodies.where((item) => item.$1 == '/ports/8080/open'), hasLength(1));
    expect(find.byType(DevViewer), findsOneWidget);
    await _finish(tester);
  });

  testWidgets('手機：「更多」的「预览开发服务器」打開全屏的預覽；「返回对话」收起後「更多」第一列是「返回预览」', (tester) async {
    final semantics = tester.ensureSemantics();
    _size(tester, touch: true);
    final fake = _Api();
    await tester.pumpWidget(_screen(_Space(fake), _session(), touch: true, prefs: Prefs.memory({'swipeHinted': true})));
    await _settle(tester);
    expect(_label('预览开发服务器，端口 5173'), findsNothing);
    await _openMore(tester);
    await tester.tap(_label('预览开发服务器 :5173'));
    await _settle(tester);
    expect(
      tester.getRect(find.byType(DevViewer)),
      rectMoreOrLessEquals(const Rect.fromLTWH(0, 0, 402, 874), epsilon: 0.1),
    );
    await tester.tap(_label('回到对话'));
    await _settle(tester);
    // 預覽留著（框還在），不畫。
    expect(find.byKey(const Key('fake-frame')), findsNothing);
    expect(find.byKey(const Key('fake-frame'), skipOffstage: false), findsOneWidget);
    final more = find.bySemanticsLabel(RegExp('^更多状态'));
    expect(tester.getSemantics(more).label, contains('预览已收起（:5173）'));
    await _openMore(tester);
    expect(_label('预览开发服务器 :5173'), findsNothing);
    await tester.tap(_label('返回预览 :5173'));
    await _settle(tester);
    expect(find.byType(DevViewer), findsOneWidget);
    expect(created, 1);
    await _finish(tester);
    semantics.dispose();
  });

  testWidgets('回覆裡點檔案：相對路徑先問伺服器（帶回覆的 uuid 與工作目錄）；電腦在右側欄「文件」裡打開', (tester) async {
    _size(tester, touch: false);
    final fake = _Api()..answer = _transcript;
    await tester.pumpWidget(
      _screen(_Space(fake), _session(), touch: false, prefs: Prefs.memory({'swipeHinted': true})),
    );
    await _settle(tester);
    final reply = tester.widget<MarkdownView>(find.byType(MarkdownView).last);
    reply.onFile!('page.html');
    await _settle(tester);
    expect(fake.bodies.firstWhere((item) => item.$1 == '/sessions/s1/locate').$2, {
      'path': 'page.html',
      'uuid': 'a1',
      'cwd': '/srv/web-app/sub',
    });
    expect(tester.widget<FilePreview>(find.byType(FilePreview)).path, '/srv/web-app/sub/page.html');
    await _finish(tester);
  });

  testWidgets('回覆裡點檔案（手機）：推入預覽那一頁，標題是檔名；絕對路徑不問伺服器', (tester) async {
    _size(tester, touch: true);
    final fake = _Api()..answer = _transcript;
    await tester.pumpWidget(_screen(_Space(fake), _session(), touch: true, prefs: Prefs.memory({'swipeHinted': true})));
    await _settle(tester);
    tester.widget<MarkdownView>(find.byType(MarkdownView).last).onFile!('/etc/hosts');
    await _settle(tester);
    expect(fake.bodies.where((item) => item.$1 == '/sessions/s1/locate'), isEmpty);
    final page = tester.widget<FilePreview>(find.byType(FilePreview));
    expect(page.path, '/etc/hosts');
    expect(page.inset, 20);
    expect(find.text('hosts'), findsWidgets);
    await _finish(tester);
  });

  testWidgets('搜尋面板的「复制当前输出」交給開著的會話畫面（終端還沒有輸出時照「复制终端输出」提示）；「⋯」的「设置」打開設定', (tester) async {
    _size(tester, touch: true);
    final fake = _Api();
    final settings = <Object?>[];
    await tester.pumpWidget(
      _screen(_Space(fake), _session(), touch: true, prefs: Prefs.memory({'swipeHinted': true}), settings: settings),
    );
    await _settle(tester);
    expect(SessionHandles.copy('s2'), isNull);
    await SessionHandles.copy('s1');
    await _settle(tester);
    expect(find.text('终端还没有输出'), findsOneWidget);
    await tester.tap(_label('更多操作').first);
    await _settle(tester);
    await tester.tap(_label('设置'));
    await _settle(tester);
    expect(settings, [null]);
    await _finish(tester);
    expect(SessionHandles.copy('s1'), isNull, reason: '畫面收掉時拿掉登記');
  });
}
