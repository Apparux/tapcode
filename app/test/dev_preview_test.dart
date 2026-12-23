// 開發伺服器的預覽頁（pages/session/dev_preview.dart，web/src/DevPreview.tsx 的 DevViewer、PreviewLogin.tsx）：測試環境沒有
// 原生的 WebView，用 debugFrameBuilder 換成假的框（記下框的設定，替平台層接上跟框裡頁面說話的管道）。數字照網頁端
// app/tool/spec/measure.mjs 的 devpreview 情境量的（手機 402×874、電腦 1280×860；App 沒有「标注」，網址列多出那一顆的寬）。
// 截圖：goldens/dev_preview_*。
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/pairing.dart' show PairingKey;
import 'package:tap_code/pages/session/dev_preview.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/web_frame.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'test_now.dart';

const origin = 'https://preview-5173.example.com';

/// 假的後端：換票（POST /ports/5173/open）、配對（/pairings…）、憑據（/tokens）。
class PreviewApi extends Api {
  PreviewApi() : super('http://fake');

  final requests = <(String, String, Object?)>[];
  var tickets = 0;

  /// 給了就等它（量「正在打开…」）。
  Completer<void>? hold;

  /// 換票失敗時的原因。
  String? failure;

  /// 認領配對的是別台（核對數字不一樣）。
  var stranger = false;

  /// 預覽拿到的鑰匙（框裡收到的那一則）：照它算核對數字。
  String? Function()? secret;

  Future<T> _call<T>(String method, String path, [Object? body]) async {
    requests.add((method, path, body));
    if (path.startsWith('/ports/')) {
      await hold?.future;
      if (failure != null) throw ApiError(failure!, 400);
      tickets += 1;
      final next = (body as Map)['path'] as String;
      final host = origin.replaceFirst('5173', path.split('/')[2]);
      return {'url': '$host/__tap/enter?ticket=t$tickets&next=${Uri.encodeComponent(next)}', 'path': next} as T;
    }
    if (method == 'POST' && path == '/pairings') {
      return {'id': 'pr1', 'code': 'c' * 32, 'short': 'ABCD2345', 'expiresAt': 1} as T;
    }
    if (method == 'GET' && path == '/pairings/pr1') {
      final key = PairingKey.from(secret?.call() ?? 'x');
      return {
        'state': 'claimed',
        'expiresAt': 1,
        'claim': {'name': 'Mac · Chrome', 'at': 1, 'check': stranger ? '0000' : key.check},
      } as T;
    }
    if (path == '/pairings/pr1/approve') {
      return {'device': 'd1', 'token': 'tk-new', 'name': '开发预览 :5173', 'expiresAt': 2} as T;
    }
    if (method == 'GET' && path == '/tokens') {
      return [
        {'id': 'tk-new', 'label': '开发预览 :5173', 'expiresAt': testNow + 86400000},
        {'id': 'tk-old', 'label': '开发预览 :5173', 'expiresAt': 5},
        {'id': 'tk-phone', 'label': 'iPhone · Safari', 'expiresAt': 5},
      ] as T;
    }
    return <String, Object?>{} as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) => _call<T>('POST', path, body);

  @override
  Future<T> delete<T>(String path) => _call<T>('DELETE', path);

  /// 換票的那幾次請求的路徑（body 的 path）。
  List<String> get opened => [
    for (final (method, path, body) in requests)
      if (method == 'POST' && path.startsWith('/ports/')) (body as Map)['path'] as String,
  ];
}

/// 建立過的框（換頁、重新載入會再建一個）與框裡收到的訊息；建了幾個框（搬位置不算）。
final frames = <FrameSpec>[];
final posted = <Map<String, Object?>>[];
var created = 0;

Widget fakeFrame(FrameSpec spec) => _FakeFrame(spec: spec);

/// 假的框：一塊白底；替平台層接上管道（收到的記在 [posted]）。
class _FakeFrame extends StatefulWidget {
  const _FakeFrame({required this.spec});

  final FrameSpec spec;

  @override
  State<_FakeFrame> createState() => _FakeFrameState();
}

class _FakeFrameState extends State<_FakeFrame> {
  late final void Function(Map<String, Object?>) _send = posted.add;

  @override
  void initState() {
    super.initState();
    created += 1;
    frames.add(widget.spec);
    widget.spec.channel?.attach(_send);
  }

  @override
  void dispose() {
    widget.spec.channel?.detach(_send);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const ColoredBox(key: Key('fake-frame'), color: Color(0xffffffff));
}

void resetFrames() {
  frames.clear();
  posted.clear();
  created = 0;
  debugFrameBuilder = fakeFrame;
}

/// 手機 402×874（觸控）或電腦 1280×860（滑鼠），1 倍。
void size(WidgetTester tester, {required bool touch}) {
  tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 頁面包上主題與介面縮放（電腦放大 14/13）；選單畫在 Navigator 的 Overlay，主題包在它外面。
Widget app(Widget page, {required bool touch, Brightness brightness = Brightness.light}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: touch,
    child: TapThemeScope(brightness: brightness, child: child!),
  ),
  home: DefaultTextStyle.merge(
    style: const TextStyle(fontFamily: testSans, leadingDistribution: TextLeadingDistribution.even),
    child: page,
  ),
);

/// 電腦上停靠在對話右邊：左邊是會話那一塊（空的），右邊 [width]（CSS 像素）是預覽。
Widget docked(Widget viewer, {double width = 560}) => Builder(
  builder: (context) => Row(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Expanded(child: ColoredBox(color: TapTheme.colorsOf(context).sessionBg)),
      SizedBox(width: width * desktopPx, child: viewer),
    ],
  ),
);

DevViewer viewer(
  PreviewApi api, {
  bool mobile = true,
  DevDock? dock,
  bool hidden = false,
  List<String>? calls,
  int port = 5173,
}) => DevViewer(
  api: api,
  port: port,
  mobile: mobile,
  hidden: hidden,
  dock: dock,
  onClose: () => calls?.add('close'),
  onHide: () => calls?.add('hide'),
);

Finder label(String text) => find.bySemanticsLabel(text);

/// 換票回來、框建好。
Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}

void main() {
  setUp(resetFrames);
  tearDown(() => debugFrameBuilder = null);

  testWidgets('手機：打開時換一張票（路徑 /，沒有標注），框裡先放一層 iframe 載入帶票的網址；上面一列照網頁端', (tester) async {
    size(tester, touch: true);
    final api = PreviewApi();
    await tester.pumpWidget(app(viewer(api), touch: true));
    await settle(tester);
    // record 的相等對裡面的 Map 只比是不是同一個物件：拆開比。
    final (method, path, body) = api.requests.first;
    expect((method, path), ('POST', '/ports/5173/open'));
    expect(body, {'path': '/', 'bridge': false, 'resume': false});
    final spec = frames.single;
    expect(spec.url, Uri.parse('$origin/__tap/enter?ticket=t1&next=%2F'));
    expect(spec.nested, isTrue);
    expect(spec.sandboxed, isFalse);
    expect(spec.title, '开发服务器 5173');
    expect(spec.channel, isNotNull);
    expect(spec.host.onMessage, isNotNull);
    // devpreview-open-phone-light.txt：上面一列 57 高（上下 6、44 的按鈕、框線 1）；「返回对话」[8,6 78×44]、
    // 「···」[350,6 44×44]；網址列 [96,14.3 175×27.4]（網頁端右邊還有 65 寬的「标注」，App 多出那一顆加間隔 4 的寬）。
    expect(tester.getRect(label('回到对话')), rectMoreOrLessEquals(const Rect.fromLTWH(8, 6, 78, 44), epsilon: 0.6));
    expect(tester.getRect(label('更多操作')), rectMoreOrLessEquals(const Rect.fromLTWH(350, 6, 44, 44), epsilon: 0.1));
    expect(
      tester.getRect(label('预览地址 /，点一下改地址')),
      rectMoreOrLessEquals(const Rect.fromLTWH(96, 14.3, 175 + 65 + 4, 27.4), epsilon: 0.6),
    );
    expect(tester.getRect(find.byKey(const Key('fake-frame'))).top, moreOrLessEquals(57, epsilon: 0.1));
    // 手機上窄的排法：沒有關閉、手機尺寸、重新加载那一排（收進「···」），網址列不寫主機。
    expect(label('关闭预览'), findsNothing);
    expect(label('手机尺寸'), findsNothing);
    expect(find.text('preview-5173.example.com'), findsNothing);
    expect(find.text('/'), findsOneWidget);
  });

  testWidgets('手機的「···」：重新加载（換一張新票，回到打開的那一頁，重新建一個框）、关闭预览（頁面不保留）', (tester) async {
    size(tester, touch: true);
    final api = PreviewApi();
    final calls = <String>[];
    await tester.pumpWidget(app(viewer(api, calls: calls), touch: true));
    await settle(tester);
    await tester.tap(label('更多操作'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(label('重新加载'), findsOneWidget);
    expect(label('手机尺寸'), findsNothing);
    expect(find.text('页面不保留'), findsOneWidget);
    await tester.tap(label('重新加载'));
    await settle(tester);
    expect(api.opened, ['/', '/']);
    expect(frames.length, 2);
    expect(frames.last.url.queryParameters['ticket'], 't2');
    await tester.tap(label('更多操作'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(label('关闭预览'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(calls, ['close']);
    await tester.tap(label('回到对话'));
    expect(calls, ['close', 'hide']);
  });

  testWidgets('網址列：點了改路徑，打的字照網頁端換成路徑（換一張新票打開那一頁）；Esc 不改', (tester) async {
    size(tester, touch: false);
    final api = PreviewApi();
    await tester.pumpWidget(app(viewer(api, mobile: false), touch: false));
    await settle(tester);
    // 電腦上寬的排法：主機（淡）接著路徑。
    expect(find.text('preview-5173.example.com'), findsOneWidget);
    await tester.tap(label('预览地址 /，点一下改地址'));
    await tester.pump();
    await tester.pump();
    expect(label('页面地址（路径）'), findsOneWidget);
    await tester.enterText(find.byType(EditableText), 'login?next=1');
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await settle(tester);
    expect(api.opened, ['/', '/login?next=1']);
    expect(frames.length, 2);
    expect(label('预览地址 /login?next=1，点一下改地址'), findsOneWidget);
    await tester.tap(label('预览地址 /login?next=1，点一下改地址'));
    await tester.pump();
    await tester.pump();
    await tester.enterText(find.byType(EditableText), '/other');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(api.opened, ['/', '/login?next=1']);
    expect(label('预览地址 /login?next=1，点一下改地址'), findsOneWidget);
  });

  testWidgets('正在打开、打不開：寫在預覽的正中間；換到票之前網址列與重新加载按不下', (tester) async {
    final semantics = tester.ensureSemantics();
    size(tester, touch: false);
    final api = PreviewApi()..hold = Completer<void>();
    await tester.pumpWidget(app(viewer(api, mobile: false), touch: false));
    // 淡入（160ms）走完才有無障礙節點。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('正在打开…'), findsOneWidget);
    expect(tester.getSemantics(label('重新加载')).flagsCollection.isEnabled.toString(), endsWith('isFalse'));
    expect(find.text(':5173'), findsOneWidget);
    api.failure = '这是 Tap-Code 自己的端口，不能预览';
    api.hold!.complete();
    await settle(tester);
    expect(find.text('这是 Tap-Code 自己的端口，不能预览'), findsOneWidget);
    expect(frames, isEmpty);
    semantics.dispose();
  });

  testWidgets('電腦全屏：關閉、網址（主機與路徑）、手机尺寸、重新加载、回到对话；放不下停靠時沒有停靠鍵；Esc 關閉', (tester) async {
    size(tester, touch: false);
    final api = PreviewApi();
    final calls = <String>[];
    await tester.pumpWidget(
      app(
        viewer(api, mobile: false, calls: calls, dock: (docked: false, canDock: false, onPrefer: (_) {})),
        touch: false,
      ),
    );
    await settle(tester);
    // devpreview-full-desktop-light.txt：上面一列 49 高；「关闭预览」[8,6 36×36]，網址列 [54,9.6 1021×28.8]（網頁端右邊還有
    // 67 寬的「标注」）、「手机尺寸」[1156,6]、「重新加载」[1196,6]、「回到对话」[1236,6]，都是 36 見方。
    expect(tester.getRect(label('关闭预览')), rectMoreOrLessEquals(const Rect.fromLTWH(8, 6, 36, 36), epsilon: 0.1));
    expect(
      tester.getRect(label('预览地址 /，点一下改地址')),
      rectMoreOrLessEquals(const Rect.fromLTWH(54, 9.6, 1021 + 67 + 4, 28.8), epsilon: 0.6),
    );
    expect(tester.getRect(label('手机尺寸')), rectMoreOrLessEquals(const Rect.fromLTWH(1156, 6, 36, 36), epsilon: 0.1));
    expect(tester.getRect(label('重新加载')), rectMoreOrLessEquals(const Rect.fromLTWH(1196, 6, 36, 36), epsilon: 0.1));
    expect(tester.getRect(label('回到对话')), rectMoreOrLessEquals(const Rect.fromLTWH(1236, 6, 36, 36), epsilon: 0.1));
    expect(label('停靠到右侧'), findsNothing);
    expect(tester.getRect(find.byKey(const Key('fake-frame'))).top, moreOrLessEquals(49, epsilon: 0.1));
    // 手机尺寸：390 寬的手機框置中，四周 18，高 min(844, 撐滿)（860 − 49 − 36 = 775）；按鈕換成「铺满」。
    await tester.tap(label('手机尺寸'));
    await tester.pump();
    final phone = tester.getRect(find.byKey(const Key('fake-frame')));
    expect(phone.width, moreOrLessEquals(390, epsilon: 0.1));
    expect(phone.height, moreOrLessEquals(775, epsilon: 0.1));
    expect(phone.top, moreOrLessEquals(49 + 18, epsilon: 0.1));
    expect(phone.center.dx, moreOrLessEquals(640, epsilon: 0.1));
    expect(label('铺满'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(calls, ['close']);
  });

  testWidgets('電腦停靠：收起预览、全屏预览；窄的時候（不到 480）只留收起與路徑，其餘收進「···」', (tester) async {
    size(tester, touch: false);
    final api = PreviewApi();
    final calls = <String>[];
    final prefer = <bool>[];
    final dock = (docked: true, canDock: true, onPrefer: prefer.add);
    await tester.pumpWidget(app(docked(viewer(api, mobile: false, calls: calls, dock: dock)), touch: false));
    await settle(tester);
    // devpreview-dock-desktop-light.txt：預覽 [720 560×]（左邊一條框線），上面一列從 721 起；「收起预览」[1196,6]、
    // 「全屏预览」[1236,6]；網址列 [775,9.6 260×28.8]（加上「标注」那一格 71）。
    expect(tester.getRect(label('关闭预览')).left, moreOrLessEquals(729, epsilon: 0.1));
    expect(
      tester.getRect(label('预览地址 /，点一下改地址')),
      rectMoreOrLessEquals(const Rect.fromLTWH(775, 9.6, 260 + 67 + 4, 28.8), epsilon: 0.6),
    );
    expect(tester.getRect(label('收起预览')), rectMoreOrLessEquals(const Rect.fromLTWH(1196, 6, 36, 36), epsilon: 0.1));
    expect(tester.getRect(label('全屏预览')), rectMoreOrLessEquals(const Rect.fromLTWH(1236, 6, 36, 36), epsilon: 0.1));
    await tester.tap(label('全屏预览'));
    await tester.tap(label('收起预览'));
    expect(prefer, [false]);
    expect(calls, ['hide']);
    // 停靠得窄（400）：devpreview-narrow-desktop-light.txt 的「收起预览」[889,6 36×36]（圖示 18）、網址列只寫路徑、「···」。
    await tester.pumpWidget(app(docked(viewer(api, mobile: false, dock: dock), width: 400), touch: false));
    await settle(tester);
    expect(tester.getRect(label('收起预览')), rectMoreOrLessEquals(const Rect.fromLTWH(889, 6, 36, 36), epsilon: 0.1));
    expect(label('全屏预览'), findsNothing);
    expect(find.text('preview-5173.example.com'), findsNothing);
    await tester.tap(label('更多操作'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    for (final item in ['重新加载', '手机尺寸', '全屏预览', '关闭预览']) {
      expect(label(item), findsOneWidget, reason: item);
    }
    await tester.tap(label('全屏预览'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(prefer, [false, false]);
  });

  testWidgets('換了連接埠：照新的連接埠換票，重新建一個框', (tester) async {
    size(tester, touch: true);
    final api = PreviewApi();
    await tester.pumpWidget(app(viewer(api), touch: true));
    await settle(tester);
    await tester.pumpWidget(app(viewer(api, port: 8080), touch: true));
    await settle(tester);
    expect([for (final (_, path, _) in api.requests) path], ['/ports/5173/open', '/ports/8080/open']);
    expect(frames.length, 2);
    expect(frames.last.url.host, 'preview-8080.example.com');
    expect(frames.last.title, '开发服务器 8080');
  });

  testWidgets('收起：預覽留著（框不重建），不畫也點不到', (tester) async {
    size(tester, touch: true);
    final api = PreviewApi();
    await tester.pumpWidget(app(viewer(api), touch: true));
    await settle(tester);
    await tester.pumpWidget(app(viewer(api, hidden: true), touch: true));
    await tester.pump();
    expect(find.byKey(const Key('fake-frame')), findsNothing);
    expect(find.byKey(const Key('fake-frame'), skipOffstage: false), findsOneWidget);
    await tester.pumpWidget(app(viewer(api), touch: true));
    await settle(tester);
    expect(find.byKey(const Key('fake-frame')), findsOneWidget);
    expect(created, 1);
  });

  group('預覽裡的 Tap-Code 登入頁（PreviewLogin.tsx）', () {
    Future<PreviewApi> open(WidgetTester tester) async {
      size(tester, touch: false);
      final api = PreviewApi()..secret = () => posted.lastOrNull?['secret'] as String?;
      await tester.pumpWidget(
        app(docked(viewer(api, mobile: false, dock: (docked: true, canDock: true, onPrefer: (_) {}))), touch: false),
      );
      await settle(tester);
      return api;
    }

    testWidgets('登入頁說它在：冒出「用这里的登录」；按了開配對、只把配對碼與鑰匙交給預覽，核對是它才允許（開发预览 :5173，7 天），收掉過期的', (tester) async {
      final api = await open(tester);
      // 不是登入頁說的、別的種類：不理。
      frames.single.host.onMessage!({'type': 'tap-code:bridge', 'here': true});
      await tester.pump();
      expect(find.text('预览里是 Tap-Code 的登录页'), findsNothing);
      frames.single.host.onMessage!({'type': 'tap-code:login-page', 'here': true});
      await tester.pump();
      expect(find.text('预览里是 Tap-Code 的登录页'), findsOneWidget);
      expect(find.text('不用凭据，预览得到自己的一台设备，7 天有效'), findsOneWidget);
      // devpreview-login-desktop-light.txt（上面多一條 46 高的標籤列）：那一條 [721,95 559×54.9]；「用这里的登录」
      // [1132,107.9 100×28]，「不用了」[1242,106.9 30×30]。
      expect(tester.getRect(label('不用了')), rectMoreOrLessEquals(const Rect.fromLTWH(1242, 60.9, 30, 30), epsilon: 0.6));
      expect(tester.getRect(find.text('用这里的登录')).center.dy, moreOrLessEquals(61.9 + 14, epsilon: 0.6));
      await tester.tap(find.text('用这里的登录'));
      await tester.pump();
      expect(find.text('正在登录预览里的 Tap-Code…'), findsOneWidget);
      expect(posted.single['type'], 'tap-code:pair');
      expect(posted.single['code'], 'c' * 32);
      expect(posted.single['secret'], matches(RegExp(r'^[0-9a-f]{64}$')));
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      await tester.pump();
      expect(find.text('预览里的 Tap-Code 登录好了'), findsOneWidget);
      expect(find.text('设备「开发预览 :5173」，7 天后要再登录一次；在「设置 → 设备与登录」里可以退出'), findsOneWidget);
      expect(api.requests.where((request) => request.$2 == '/pairings/pr1/approve').single.$3, {
        'name': '开发预览 :5173',
        'validDays': 7,
      });
      await tester.pump();
      expect(api.requests.where((request) => request.$1 == 'DELETE').map((request) => request.$2), ['/tokens/tk-old']);
      // 允許過的配對不收掉；6 秒後收起，那時還是登入頁的話換回「用这里的登录」。
      expect(api.requests.where((request) => request.$2 == '/pairings/pr1' && request.$1 == 'DELETE'), isEmpty);
      await tester.pump(const Duration(seconds: 6));
      expect(find.text('预览里是 Tap-Code 的登录页'), findsOneWidget);
      frames.single.host.onMessage!({'type': 'tap-code:login-page', 'here': false});
      await tester.pump();
      expect(find.text('预览里是 Tap-Code 的登录页'), findsNothing);
    });

    testWidgets('認領的不是交出去的那把鑰匙：拒絕、寫明原因，可以再試一次；「不用了」收起', (tester) async {
      final api = await open(tester);
      api.stranger = true;
      frames.single.host.onMessage!({'type': 'tap-code:login-page', 'here': true});
      await tester.pump();
      await tester.tap(find.text('用这里的登录'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      await tester.pump();
      expect(find.text('没能登录预览里的 Tap-Code'), findsOneWidget);
      expect(find.text('有别的设备先认领了这次登录，已经拒绝；再试一次'), findsOneWidget);
      expect(find.text('再试一次'), findsOneWidget);
      expect(api.requests.map((request) => request.$2), contains('/pairings/pr1/reject'));
      await tester.tap(label('关闭'));
      await tester.pump();
      expect(find.text('没能登录预览里的 Tap-Code'), findsNothing);
    });
  });

  for (final brightness in lightOnly) {
    testWidgets('截圖：手機全屏、電腦停靠與登入那一條（${brightness.name}）', (tester) async {
      size(tester, touch: true);
      final api = PreviewApi();
      await tester.pumpWidget(app(viewer(api), touch: true, brightness: brightness));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 200));
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/dev_preview_phone_${brightness.name}.png'),
      );
      size(tester, touch: false);
      await tester.pumpWidget(const SizedBox());
      resetFrames();
      await tester.pumpWidget(
        app(
          docked(viewer(api, mobile: false, dock: (docked: true, canDock: true, onPrefer: (_) {}))),
          touch: false,
          brightness: brightness,
        ),
      );
      await settle(tester);
      frames.single.host.onMessage!({'type': 'tap-code:login-page', 'here': true});
      await tester.pump(const Duration(milliseconds: 200));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/dev_preview_dock_${brightness.name}.png'));
    });
  }

  testWidgets('截圖：電腦全屏的手机尺寸', (tester) async {
    size(tester, touch: false);
    final api = PreviewApi();
    await tester.pumpWidget(
      app(viewer(api, mobile: false, dock: (docked: false, canDock: true, onPrefer: (_) {})), touch: false),
    );
    await settle(tester);
    await tester.tap(label('手机尺寸'));
    // 「铺满」開著的淡灰底有 150ms 的過場：先畫一格再推時間。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/dev_preview_phone_size_light.png'));
  });
}
