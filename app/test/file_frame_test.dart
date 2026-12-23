// 右側欄「文件」預覽網頁與 PDF（pages/session/files_panel.dart 的框、ui/web_frame.dart）：測試環境沒有原生的 WebView，用
// debugFrameBuilder 換成假的框（記下要打開的網址與沙盒，測試照它叫載入完、失敗、換網址、腳本的對話框）。截圖跟網頁端
// measure.mjs 的 frame 情境比（app/tool/preview/frame-samples.mjs 的 report.html、report.pdf）。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/pages/session/inspector.dart';
import 'package:tap_code/platform/open_url.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show TapTextButton;
import 'package:tap_code/ui/web_frame.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'flutter_test_config.dart';
import 'inspector_test.dart' show desktopWrap, events, session, wrap;

/// 假的後端：換預覽網址（POST /sessions/s1/preview）照 [kind] 回答，[hold] 給了就等它；檔案清單是空的。
class _Api extends Api {
  _Api() : super('http://fake');

  final requests = <(String, String, Object?)>[];
  var kind = 'html';
  Completer<void>? hold;

  /// 換預覽網址失敗時的原因。
  String? failure;

  var _nonce = 0;

  Future<T> _call<T>(String method, String path, [Object? body]) async {
    requests.add((method, path, body));
    if (path.endsWith('/preview')) {
      await hold?.future;
      if (failure != null) throw ApiError(failure!, 404);
      _nonce += 1;
      final name = kind == 'pdf' ? 'report.pdf' : 'report.html';
      return {
        'kind': kind,
        'url': '/api/v1/preview/n$_nonce/$name',
        'size': kind == 'pdf' ? 1096 : 1627,
        'name': name,
        'mime': kind == 'pdf' ? 'application/pdf' : 'text/html; charset=utf-8',
      } as T;
    }
    if (path.contains('/files')) return {'files': <Object>[], 'truncated': false} as T;
    return <String, Object?>{} as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) => _call<T>('POST', path, body);
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _Api fake;

  @override
  Api get api => fake;
}

/// 每建立一個框記一筆（換預覽網址會重新建一個）。
final frames = <FrameSpec>[];
FrameSpec? _latest;

/// 最後一個框現在的設定（外層重建時回呼換了新的）。
FrameSpec get frame => _latest!;

Widget _fakeFrame(FrameSpec spec) => _FakeFrame(spec: spec);

/// 假的框：一塊白底。
class _FakeFrame extends StatefulWidget {
  const _FakeFrame({required this.spec});

  final FrameSpec spec;

  @override
  State<_FakeFrame> createState() => _FakeFrameState();
}

class _FakeFrameState extends State<_FakeFrame> {
  @override
  void initState() {
    super.initState();
    frames.add(widget.spec);
    _latest = widget.spec;
  }

  @override
  void didUpdateWidget(_FakeFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    _latest = widget.spec;
  }

  @override
  Widget build(BuildContext context) => const ColoredBox(key: Key('fake-frame'), color: Color(0xffffffff));
}

class _Harness {
  final api = _Api();
  late final space = _Space(api);
  final view = ValueNotifier(defaultView.patch(tab: InspectorTab.files, file: const FileTarget.file('report.html')));

  InspectorData get data =>
      InspectorData(space: space, session: session, onMissing: (_) {}, feed: Fixed(events), available: true);

  Widget build({bool sheet = true}) => Builder(
    builder: (context) => DefaultTextStyle.merge(
      style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
      child: ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: Inspector(data: data, view: view, sheet: sheet, onClose: () {}),
      ),
    ),
  );
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  setUp(() {
    clearInspectorViews();
    frames.clear();
    debugFrameBuilder = _fakeFrame;
  });
  tearDown(() => debugFrameBuilder = null);

  testWidgets('網頁：讀取中先照副檔名撐滿，換到網址後放進框（加沙盒、預覽網址），載入完拿掉「正在载入…」', (tester) async {
    await phone(tester);
    final h = _Harness()..api.hold = Completer();
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await _settle(tester);
    // 換網址的請求還沒回來：「正在准备预览…」在上面那一列底下的整塊置中（網頁端量的 y=484.3）。
    final pending = find.text('正在准备预览…');
    expect(pending, findsOneWidget);
    expect(tester.getRect(pending).top, closeTo(484.3, 1.5));
    await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/file_frame_link_light.png'));
    h.api.hold!.complete();
    await _settle(tester);
    expect(frames, hasLength(1));
    expect(frame.url.toString(), 'http://fake/api/v1/preview/n1/report.html');
    expect(frame.sandboxed, isTrue);
    expect(frame.title, 'report.html');
    // 框：上面那一列（44 高）底下撐到底（留 16），左右各 14（網頁端 iframe [15,102 373×756]，這裡沒有面板左邊那 1 的框線）。
    final box = tester.getRect(find.byKey(const Key('fake-frame')));
    expect(box.top, closeTo(103, 0.5));
    expect(box.bottom, closeTo(857, 0.5));
    expect(box.left, closeTo(15, 0.5));
    expect(box.right, closeTo(387, 0.5));
    expect(find.text('正在载入…'), findsOneWidget);
    expect(find.text('1.6 KB'), findsOneWidget);
    // 最右邊的按鈕（「下载」，位於「在新窗口打开」後面）比內容多出 8（網頁端 `.preview-open` 的
    // margin-right: -8px）。
    expect(tester.getRect(find.widgetWithText(TapTextButton, '下载')).right, closeTo(396, 0.5));
    expect(
      tester.getRect(find.widgetWithText(TapTextButton, '在新窗口打开')).right,
      lessThan(tester.getRect(find.widgetWithText(TapTextButton, '下载')).left),
    );
    await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/file_frame_loading_light.png'));
    frame.host.onLoad();
    await tester.pump();
    expect(find.text('正在载入…'), findsNothing);
    await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/file_frame_light.png'));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('網頁（深色）：框照樣是白底，框線是深色主題的', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(wrap(h.build(), Brightness.dark));
    await _settle(tester);
    frame.host.onLoad();
    await tester.pump();
    await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/file_frame_dark.png'));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('電腦的右側欄：框撐滿卡片，上面那一列照網頁端（1280×860 量的）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final h = _Harness();
    await tester.pumpWidget(
      desktopWrap(
        Builder(
          builder: (context) => ColoredBox(
            color: TapTheme.colorsOf(context).bg,
            child: Align(
              alignment: Alignment.centerRight,
              child: InspectorPanel(data: h.data, view: h.view, room: 1008, floating: false, onClose: () {}),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    // 打開時卡片滑進來、淡入（200 毫秒），等它到位。
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    frame.host.onLoad();
    await tester.pump();
    // 網頁端：右側欄 [832,46 448×814]（預覽時放寬），iframe [855,187 402×648]；假的框是 iframe 框線裡面的那一塊。
    final panel = tester.getRect(find.byType(InspectorPanel));
    final box = tester.getRect(find.byKey(const Key('fake-frame')));
    expect(panel.width, closeTo(448, 1));
    expect(box.left - panel.left, closeTo(24, 1));
    expect(panel.right - box.right, closeTo(24, 1));
    expect(box.top - panel.top, closeTo(142, 1.5));
    expect(panel.bottom - box.bottom, closeTo(26, 1.5));
    // 框裡的網頁照畫面上的點排（網頁端的 iframe 不跟著整個畫面放大 14/13）：框自己的大小就是畫面上的大小。以前框跟著
    // 放大，畫面上 400 寬的框裡 innerWidth 是 371（macOS 實測值）。
    final own = tester.getSize(find.byKey(const Key('fake-frame')));
    expect(own.width, closeTo(box.width, 0.01));
    expect(own.height, closeTo(box.height, 0.01));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/file_frame_desktop_light.png'));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('PDF：框不加沙盒（網頁端 Frame 的 sandboxed）；上面那一列有「在新窗口打开」', (tester) async {
    await phone(tester);
    final h = _Harness()
      ..api.kind = 'pdf'
      ..view.value = defaultView.patch(tab: InspectorTab.files, file: const FileTarget.file('report.pdf'));
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await _settle(tester);
    expect(frame.url.path, '/api/v1/preview/n1/report.pdf');
    expect(frame.sandboxed, isFalse);
    final opened = <Uri>[];
    final original = urlLauncher;
    addTearDown(() => urlLauncher = original);
    urlLauncher = (uri) async {
      opened.add(uri);
      return true;
    };
    await tester.tap(find.text('在新窗口打开'));
    expect(opened.single.toString(), 'http://fake/api/v1/preview/n1/report.pdf');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('框裡換網址：同一個預覽底下的照常打開，點了外部連結交給系統的瀏覽器（一次點擊一次），頁面自己跳的擋下', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await _settle(tester);
    frame.host.onLoad();
    await tester.pump();
    final opened = <Uri>[];
    final original = urlLauncher;
    addTearDown(() => urlLauncher = original);
    urlLauncher = (uri) async {
      opened.add(uri);
      return true;
    };
    bool navigate(String url, {bool main = true}) => frame.host.onNavigate(Uri.parse(url), main);
    expect(navigate('http://fake/api/v1/preview/n1/docs/guide.html'), isTrue);
    expect(navigate('https://www.youtube.com/embed/x', main: false), isTrue);
    // 沒點：頁面自己跳到外面，擋下、不開瀏覽器。
    expect(navigate('https://example.com/'), isFalse);
    expect(opened, isEmpty);
    // 點了框裡的連結：交給系統的瀏覽器，框不換。
    await tester.tapAt(tester.getCenter(find.byKey(const Key('fake-frame'))));
    expect(navigate('https://example.com/'), isFalse);
    await tester.pump();
    expect(opened.map((uri) => '$uri'), ['https://example.com/']);
    // 同一次點擊又要開一次（頁面在點擊裡又開新視窗）：擋下。
    expect(navigate('https://example.org/'), isFalse);
    await tester.pump();
    expect(opened, hasLength(1));
    // 點了很久以後才跳：不算點了。
    await tester.tapAt(tester.getCenter(find.byKey(const Key('fake-frame'))));
    await tester.pump(const Duration(seconds: 2));
    expect(navigate('https://example.org/'), isFalse);
    expect(opened, hasLength(1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('框載入失敗：寫明原因與「重试」，重试換一個新的預覽網址、重新建框', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await _settle(tester);
    frame.host.onError('未能连接到服务器。');
    await tester.pump();
    expect(find.text('载入失败：未能连接到服务器。'), findsOneWidget);
    expect(find.byKey(const Key('fake-frame')), findsNothing);
    await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/file_frame_error_light.png'));
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(h.api.requests.where((request) => request.$2.endsWith('/preview')), hasLength(2));
    expect(frames, hasLength(2));
    expect(frame.url.path, '/api/v1/preview/n2/report.html');
    expect(find.text('正在载入…'), findsOneWidget);
    // 沒有說明的失敗（網頁的程序結束）。
    frame.host.onError('');
    await tester.pump();
    expect(find.text('载入失败'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('換預覽網址失敗：撐滿高度寫原因（網頁端的 error 情境），「重试」', (tester) async {
    await phone(tester);
    final h = _Harness()..api.failure = '文件不存在';
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await _settle(tester);
    expect(find.text('文件不存在'), findsOneWidget);
    // 網頁端：警示 y=435.6、字 y=463.6、「重试」y=492.9。
    expect(tester.getRect(find.text('文件不存在')).top, closeTo(463.6, 1.5));
    expect(frames, isEmpty);
    await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/file_frame_failed_light.png'));
    h.api.failure = null;
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(frames, hasLength(1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('網頁的 alert、confirm、prompt（網頁端沙盒的 allow-modals）用系統樣式的對話框', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await _settle(tester);
    // 先載入完（不然「正在载入…」的轉圈一直在動，等不到畫面停下）。
    frame.host.onLoad();
    await tester.pump();
    final alert = frame.host.onAlert('脚本可以运行');
    await tester.pumpAndSettle();
    expect(find.text('脚本可以运行'), findsOneWidget);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    await alert;
    expect(find.text('脚本可以运行'), findsNothing);
    var confirm = frame.host.onConfirm('要继续吗？');
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(await confirm, isTrue);
    confirm = frame.host.onConfirm('要继续吗？');
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(await confirm, isFalse);
    var prompt = frame.host.onPrompt('你的名字', '小明');
    await tester.pumpAndSettle();
    expect(find.text('小明'), findsOneWidget);
    await tester.enterText(find.byType(CupertinoTextField), '小红');
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(await prompt, '小红');
    prompt = frame.host.onPrompt('你的名字', '');
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(await prompt, isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('沒有放網頁的框（Linux 這類）：寫明不能預覽，「在新窗口打开」在卡片上', (tester) async {
    debugFrameBuilder = null;
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await _settle(tester);
    expect(frames, isEmpty);
    expect(find.text('这种文件不能在这里预览。'), findsOneWidget);
    expect(find.text('1.6 KB · text/html'), findsOneWidget);
    // 網頁端 FileCard（frame-pdf 量的）：檔名 y=172、大小 197.5、說明 219.5、按鈕 256.8。
    expect(tester.getRect(find.text('report.html').last).top, closeTo(172, 1));
    expect(tester.getRect(find.text('这种文件不能在这里预览。')).top, closeTo(219.5, 1));
    await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/file_frame_card_light.png'));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('拉出右側欄的途中（FrameStill）不開框', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(wrap(FrameStill(child: h.build()), Brightness.light));
    await _settle(tester);
    expect(frames, isEmpty);
    expect(find.text('正在载入…'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  group('手機的一頁往右滑收起', () {
    Future<_Harness> open(WidgetTester tester) async {
      await phone(tester);
      final h = _Harness();
      final data = ValueNotifier(h.data);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: Builder(
            builder: (context) => GestureDetector(
              key: const Key('home'),
              onTap: () => showInspectorSheet(context, data: data, view: h.view),
              child: const ColoredBox(color: Color(0xffeeeeee), child: SizedBox.expand()),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('home')));
      // 推入一頁（280 毫秒）；框還沒載入完時「正在载入…」一直在轉，不用 pumpAndSettle。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(Inspector), findsOneWidget);
      frame.host.onLoad();
      await tester.pump();
      return h;
    }

    Future<void> swipe(WidgetTester tester, {int fingers = 1, Finder? target}) async {
      final center = tester.getCenter(target ?? find.byKey(const Key('fake-frame')));
      final gestures = [
        for (var i = 0; i < fingers; i++)
          await tester.startGesture(center + Offset(0, i * 60.0), kind: PointerDeviceKind.touch),
      ];
      for (var step = 1; step <= 10; step++) {
        await gestures.first.moveBy(const Offset(25, 0), timeStamp: Duration(milliseconds: step * 16));
        await tester.pump(const Duration(milliseconds: 16));
      }
      for (final gesture in gestures) {
        await gesture.up(timeStamp: const Duration(milliseconds: 200));
      }
      await tester.pumpAndSettle();
    }

    testWidgets('框裡的網頁還沒往右捲：往右滑先逐層退回文件清單，再滑才收起整個右側欄（不會被框吃掉）', (tester) async {
      final h = await open(tester);
      // M11/X4(2)：二級預覽頁往右滑只退回一級清單，頂層再右滑才關閉整個 Inspector。
      await swipe(tester);
      expect(h.view.value.file, isNull);
      expect(find.byKey(const Key('fake-frame')), findsNothing);
      expect(find.byType(Inspector), findsOneWidget);
      await swipe(tester, target: find.byType(Inspector));
      expect(find.byType(Inspector), findsNothing);
    });

    testWidgets('框裡的網頁捲到右邊、還能往左捲：往右滑讓給網頁，不退回也不收起；捲回最左邊再滑先退清單再收起', (tester) async {
      final h = await open(tester);
      frame.host.onScroll(120);
      await swipe(tester);
      expect(h.view.value.file, isNotNull);
      expect(find.byKey(const Key('fake-frame')), findsOneWidget);
      expect(find.byType(Inspector), findsOneWidget);
      frame.host.onScroll(0);
      await swipe(tester);
      expect(h.view.value.file, isNull);
      expect(find.byKey(const Key('fake-frame')), findsNothing);
      expect(find.byType(Inspector), findsOneWidget);
      await swipe(tester, target: find.byType(Inspector));
      expect(find.byType(Inspector), findsNothing);
    });

    testWidgets('兩根手指（縮放）：不收起', (tester) async {
      await open(tester);
      await swipe(tester, fingers: 2);
      expect(find.byKey(const Key('fake-frame')), findsOneWidget);
      expect(find.byType(Inspector), findsOneWidget);
    });
  });
}
