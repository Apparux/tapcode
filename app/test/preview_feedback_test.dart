// 「标注」（pages/session/preview_feedback.dart、file_annotator.dart）：測試環境沒有原生的 WebView，
// 用 debugFrameBuilder 換成假的框（記下框的設定、替平台層接上管道），標注腳本說的話由測試交給框的 onMessage。
// 放進輸入卡的那段話跟網頁端的 feedbackText 用同樣的記號算出來的逐字相同。數字照 app/tool/spec/annotate.mjs 量的
// （手機 402×874、電腦 1280×860）。截圖：goldens/annotate_*。
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/preview_feedback.dart' show ComposerFeedback;
import 'package:tap_code/pages/session/file_annotator.dart';
import 'package:tap_code/pages/session/image_markup.dart' show MarkupRefused;
import 'package:tap_code/pages/session/preview_feedback.dart';
import 'package:tap_code/state/feedback_drafts.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show TapButton;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/web_frame.dart';

import 'flutter_test_config.dart' show testSans;

final frames = <FrameSpec>[];
final posted = <Map<String, Object?>>[];

Widget fakeFrame(FrameSpec spec) => _FakeFrame(spec: spec);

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
  debugFrameBuilder = fakeFrame;
}

void size(WidgetTester tester, {required bool touch}) {
  tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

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

Finder label(String text) => find.bySemanticsLabel(text);

Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}

/// 標注腳本傳回的截圖：一張 402×764 的「網頁」（白底、標題外面一個紅框、幾條灰的字、一顆按鈕），截圖測試看得出放在哪裡、多大。
final png = () {
  final page = img.Image(width: 402, height: 764)..clear(img.ColorRgb8(255, 255, 255));
  img.fillRect(page, x1: 24, y1: 30, x2: 160, y2: 58, color: img.ColorRgb8(34, 34, 34));
  img.drawRect(page, x1: 22, y1: 26, x2: 380, y2: 62, color: img.ColorRgb8(229, 72, 77), thickness: 2);
  for (var line = 0; line < 3; line++) {
    img.fillRect(
      page,
      x1: 24,
      y1: 90 + line * 24,
      x2: 340 - line * 60,
      y2: 100 + line * 24,
      color: img.ColorRgb8(180, 180, 186),
    );
  }
  img.fillRect(page, x1: 24, y1: 180, x2: 88, y2: 222, color: img.ColorRgb8(91, 91, 214));
  return Uint8List.fromList(img.encodePng(page));
}();

/// 假的後端：HTML 檔的預覽網址（`POST /sessions/s1/preview`）；記下請求與標頭。
class AnnotateApi extends Api {
  AnnotateApi() : super('http://fake');

  final requests = <({String method, String path, Object? body, Map<String, String> headers})>[];

  Future<T> _call<T>(String method, String path, Object? body, [Map<String, String> headers = const {}]) async {
    requests.add((method: method, path: path, body: body, headers: headers));
    if (path == '/sessions/s1/preview') {
      return {
        'url': '/api/v1/preview/abc/report.html',
        'kind': 'html',
        'name': 'report.html',
        'size': 966,
        'mime': 'text/html',
      } as T;
    }
    return <String, Object?>{} as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path, null);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) => _call<T>('POST', path, body);

  @override
  Future<T> postWith<T>(String path, Object? body, Map<String, String> headers) =>
      _call<T>('POST', path, body, headers);
}

class AnnotateSpace extends ServerSpace {
  AnnotateSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final AnnotateApi fake;

  @override
  Api get api => fake;
}

/// 標注腳本對外面說的一句話（交給最後建的那個框）。
void say(Map<String, Object?> data) => frames.last.host.onMessage!({'tap': 'tap-bridge', ...data});

/// 標注腳本送給外面的（只看標注腳本的）。
List<Map<String, Object?>> get told => [
  for (final item in posted)
    if (item['tap'] == 'tap-bridge') item,
];

const _ready = {
  'type': 'ready',
  'url': 'http://fake/api/v1/preview/abc/report.html',
  'viewport': {'width': 940, 'height': 811},
  'scroll': {'x': 0, 'y': 0},
  'errors': <Object?>[],
};

/// 網頁端量的三處記號（annotate-marks-desktop-light 的那三處）。
const _picks = [
  {
    'index': 1,
    'kind': 'element',
    'selector': 'body > h1.title',
    'tag': 'h1',
    'text': '本周进展',
    'rect': {'x': 24, 'y': 24, 'width': 892, 'height': 45},
    'styles': {'fontSize': '28px', 'fontWeight': '700'},
  },
  {
    'index': 2,
    'kind': 'element',
    'selector': 'button#save',
    'tag': 'button',
    'text': '保存',
    'rect': {'x': 24, 'y': 124, 'width': 64, 'height': 42},
    'styles': {'fontSize': '15px'},
  },
  {
    'index': 3,
    'kind': 'region',
    'selector': 'body > section.card',
    'tag': 'section',
    'text': '下周计划 接入支付与消息通知。',
    'rect': {'x': 30, 'y': 188, 'width': 880, 'height': 132},
    'styles': <String, String>{},
    'page': {'x': 30, 'y': 188, 'width': 880, 'height': 132},
  },
];

const _errors = [
  {'kind': 'console', 'text': '示例报错：图表数据为空', 'count': 1},
  {'kind': 'request', 'text': 'GET /api/v1/preview/abc/missing.json → 404', 'count': 2},
];

/// 網頁端 previewFeedback.ts 的 feedbackText 用同樣的三處記號、說明與報錯算出來的（node 跑 web/src/previewFeedback.ts）。
const _expectedFile =
    '界面反馈：移动端的间距缩小一半\n'
    '文件：docs/report.html（视口 940×811）\n'
    '截图：@.tap-code/uploads/preview-1.png（红框编号对应下面 3 处）\n'
    '1. body > h1.title「本周进展」：标题再大一点（位置 24,24，892×45，字号 28px）\n'
    '2. button#save「保存」：按钮改成圆角（位置 24,124，64×42，字号 15px）\n'
    '3. 框出的一块，在 body > section.card 里，里面有「下周计划 接入支付与消息通知。」：卡片留白太多（位置 30,188，880×132）\n'
    '页面报错（2 条）：\n'
    '- console.error：示例报错：图表数据为空\n'
    '- 请求失败：GET /api/v1/preview/abc/missing.json → 404（2 次）';

/// HTML 檔的標注，記下放進輸入卡的與關掉的次數。
({List<ComposerFeedback> sent, List<String> closed}) _calls() => (sent: <ComposerFeedback>[], closed: <String>[]);

Widget annotator(
  AnnotateSpace space,
  ({List<ComposerFeedback> sent, List<String> closed}) calls, {
  required bool mobile,
}) => FileAnnotator(
  space: space,
  session: 's1',
  path: 'docs/report.html',
  mobile: mobile,
  onFeedback: (feedback) async {
    calls.sent.add(feedback);
    return true;
  },
  onClose: () => calls.closed.add('close'),
);

/// 標注腳本連上、做了三處記號、寫了說明、報了兩條錯（電腦）。
Future<void> _marked(WidgetTester tester) async {
  say(_ready);
  await tester.pump();
  for (final pick in _picks) {
    say({'type': 'picked', 'pick': pick});
    await tester.pump();
  }
  say({'type': 'errors', 'list': _errors});
  await tester.pump();
}

Future<void> _type(WidgetTester tester, String field, String text) async {
  final input = find.descendant(of: label(field), matching: find.byType(EditableText));
  await tester.tap(input.first);
  await tester.pump();
  await tester.enterText(input.first, text);
  await tester.pump();
}

void main() {
  setUp(() {
    resetFrames();
    FeedbackDrafts.resetShared();
  });
  tearDown(() {
    debugFrameBuilder = null;
    debugPickShot = null;
  });

  testWidgets('HTML 檔的標注（電腦）：換開了標注的預覽網址（Origin 是 App 連的那台），外殼頁放在那台、iframe 加沙盒；連上之後'
      '三種工具，點了送給標注腳本', (tester) async {
    size(tester, touch: false);
    final api = AnnotateApi();
    final calls = _calls();
    await tester.pumpWidget(app(annotator(AnnotateSpace(api), calls, mobile: false), touch: false));
    await settle(tester);
    final request = api.requests.single;
    expect(request.path, '/sessions/s1/preview');
    expect(request.body, {'path': 'docs/report.html', 'bridge': true});
    expect(request.headers, {'Origin': 'http://fake'});
    final spec = frames.single;
    expect(spec.url, Uri.parse('http://fake/api/v1/preview/abc/report.html'));
    expect((spec.nested, spec.sandboxed, spec.bridge), (true, true, true));
    expect((spec.shellOrigin, spec.frameOrigin), ('http://fake', 'null'));
    expect(spec.title, 'report.html');
    // 框載入完：問一次標注腳本在不在（網頁端 iframe 的 onLoad；原生的外殼頁在 iframe 每次載入完也問）。
    spec.host.onLoad();
    expect(told.last, {'tap': 'tap-bridge', 'type': 'hello'});
    expect(find.text('正在连上预览页的标注脚本…'), findsOneWidget);
    // annotate-file-desktop-light：上面一列 49 高；面板在右邊 340 寬（x=940），工具一排三顆、各 99.7 寬。
    expect(tester.getRect(label('关闭标注').first), rectMoreOrLessEquals(const Rect.fromLTWH(8, 6, 36, 36), epsilon: 0.6));
    say(_ready);
    await tester.pump();
    expect(find.text('正在连上预览页的标注脚本…'), findsNothing);
    expect(find.textContaining('用「点元素」「框一块」「手绘」在预览上做记号'), findsOneWidget);
    final panel = tester.getRect(label('标注').last);
    expect(panel.left, moreOrLessEquals(940, epsilon: 0.6));
    expect(panel.width, moreOrLessEquals(340, epsilon: 0.6));
    expect(tester.getRect(label('点元素')), rectMoreOrLessEquals(const Rect.fromLTWH(955, 105, 99.7, 28), epsilon: 1));
    expect(tester.getRect(label('手绘')), rectMoreOrLessEquals(const Rect.fromLTWH(1166.3, 105, 99.7, 28), epsilon: 1));
    await tester.tap(label('点元素'));
    await tester.pump();
    expect(told.last, {'tap': 'tap-bridge', 'type': 'tool', 'tool': 'element'});
    // 再點一次關掉。
    await tester.tap(label('点元素'));
    await tester.pump();
    expect(told.last, {'tap': 'tap-bridge', 'type': 'tool', 'tool': null});
    // 「放进输入框」沒東西時按不下。
    expect(
      tester
          .widget<TapButton>(find.byWidgetPredicate((widget) => widget is TapButton && widget.label == '放进输入框'))
          .onPressed,
      isNull,
    );
  });

  testWidgets('HTML 檔的標注（電腦）：三處記號、每處的說明、要改什么、附上頁面報錯；放進輸入框時自動照一張截圖，那段話跟網頁端'
      '逐字相同，送出後清掉頁面上的記號與草稿', (tester) async {
    size(tester, touch: false);
    final api = AnnotateApi();
    final calls = _calls();
    await tester.pumpWidget(app(annotator(AnnotateSpace(api), calls, mobile: false), touch: false));
    await settle(tester);
    await _marked(tester);
    expect(find.text('body > h1.title'), findsOneWidget);
    expect(find.text('「本周进展」'), findsOneWidget);
    expect(find.text('框出的一块'), findsOneWidget);
    expect(find.text('body > section.card'), findsOneWidget);
    expect(label('附上页面报错（2 条）'), findsOneWidget);
    expect(find.text('GET /api/v1/preview/abc/missing.json → 404（2 次）'), findsOneWidget);
    await _type(tester, '第 1 处要怎么改', '标题再大一点');
    await _type(tester, '第 2 处要怎么改', '按钮改成圆角');
    await _type(tester, '第 3 处要怎么改', '卡片留白太多');
    await _type(tester, '要改什么', '移动端的间距缩小一半');
    // 電腦版標記清單上方新增「已标 N 处」與「撤销上一处」標頭列（高 40），第一處編號位於 [955,187]。
    expect(
      tester.getRect(find.byType(MarkNumber).first),
      rectMoreOrLessEquals(const Rect.fromLTWH(955, 187, 20, 20), epsilon: 1),
    );
    await expectLater(find.byType(FileAnnotator), matchesGoldenFile('goldens/annotate_file_desktop_light.png'));
    await tester.tap(label('放进输入框'));
    await tester.pump();
    // 記號改過、沒有自己截的：先照一張（標注腳本照這一屏、畫上記號）。
    expect(told.last, {'tap': 'tap-bridge', 'type': 'capture'});
    say({'type': 'captured', 'image': png, 'mime': 'image/png', 'width': 940, 'height': 811, 'url': 'x'});
    await tester.pump();
    await tester.pump();
    final sent = calls.sent.single;
    expect(sent.image, png);
    expect((sent.name, sent.type), ('preview.png', 'image/png'));
    expect(sent.compose('@.tap-code/uploads/preview-1.png'), _expectedFile);
    // 放好了：關掉標注，頁面上的記號拿掉、草稿清掉（下次打開是空的）。
    expect(calls.closed, ['close']);
    expect(told.last, {'tap': 'tap-bridge', 'type': 'clear'});
    expect(FeedbackDrafts.shared.peek('file:s1:docs/report.html')?.filled ?? false, isFalse);
  });

  testWidgets('放不進輸入卡（會話結束了、截圖傳不上去）：會話畫面丟出的原因寫在面板上，標注不關，記號與草稿留著', (tester) async {
    size(tester, touch: false);
    final api = AnnotateApi();
    final closed = <String>[];
    await tester.pumpWidget(
      app(
        FileAnnotator(
          space: AnnotateSpace(api),
          session: 's1',
          path: 'docs/report.html',
          mobile: false,
          // 會話畫面的 _putFeedback：會話結束了照實丟出原因（self_annotate_session_test.dart 驗會話畫面那一邊）。
          onFeedback: (feedback) async => throw const MarkupRefused('会话已经结束，没有输入框可以放'),
          onClose: () => closed.add('close'),
        ),
        touch: false,
      ),
    );
    await settle(tester);
    await _marked(tester);
    await _type(tester, '要改什么', '移动端的间距缩小一半');
    await tester.tap(label('放进输入框'));
    await tester.pump();
    say({'type': 'captured', 'image': png, 'mime': 'image/png', 'width': 940, 'height': 811, 'url': 'x'});
    await tester.pump();
    await tester.pump();
    expect(find.text('会话已经结束，没有输入框可以放'), findsOneWidget);
    expect(closed, isEmpty);
    expect(told.where((item) => item['type'] == 'clear'), isEmpty);
    expect(find.text('body > h1.title'), findsOneWidget);
    expect(FeedbackDrafts.shared.peek('file:s1:docs/report.html')?.filled, isTrue);
    // 又能再按一次（不卡在「正在放进输入框」）。
    expect(
      tester
          .widget<TapButton>(find.byWidgetPredicate((widget) => widget is TapButton && widget.label == '放进输入框'))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('HTML 檔的標注：去掉一處後編號往前補；不勾附上頁面報錯時不寫報錯；草稿留在這台裝置，關掉再打開還在', (tester) async {
    size(tester, touch: false);
    final api = AnnotateApi();
    final calls = _calls();
    await tester.pumpWidget(app(annotator(AnnotateSpace(api), calls, mobile: false), touch: false));
    await settle(tester);
    await _marked(tester);
    await _type(tester, '第 2 处要怎么改', '按钮改成圆角');
    await tester.tap(label('去掉第 1 处'));
    await tester.pump();
    expect(told.last, {'tap': 'tap-bridge', 'type': 'remove', 'index': 1});
    expect(find.text('body > h1.title'), findsNothing);
    // 原本的第 2 處變成第 1 處，說明跟著它。
    expect(
      tester
          .widget<EditableText>(find.descendant(of: label('第 1 处要怎么改'), matching: find.byType(EditableText)))
          .controller
          .text,
      '按钮改成圆角',
    );
    await tester.tap(label('附上页面报错（2 条）'));
    await tester.pump();
    expect(find.text('GET /api/v1/preview/abc/missing.json → 404（2 次）'), findsNothing);
    // 關掉再打開：說明與記號還在。
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(app(annotator(AnnotateSpace(api), calls, mobile: false), touch: false));
    await settle(tester);
    say(_ready);
    await tester.pump();
    expect(find.text('button#save'), findsOneWidget);
    // 預覽頁重新載入過：之前的記號畫回去（不帶說明）。
    final restore = told.firstWhere((item) => item['type'] == 'restore');
    expect((restore['marks'] as List).length, 2);
    expect(((restore['marks'] as List).first as Map).containsKey('note'), isFalse);
    say({
      'type': 'restored',
      'found': [2],
    });
    await tester.pump();
    // 第 1 處在現在這一頁找不到了。
    expect(find.text('有 1 处在现在这一页找不到了（换了页面或改过结构），说明照样会送出。'), findsOneWidget);
    await tester.tap(label('清空草稿'));
    await tester.pump();
    expect(find.text('button#save'), findsNothing);
  });

  testWidgets('「这里要怎么改」跟其他文字欄位同一種框（.input-label input）：底色、1 寬的框、圓角 8，電腦上一行字撐到 39；'
      '聚焦時框變主色、外面一圈光暈', (tester) async {
    size(tester, touch: false);
    final api = AnnotateApi();
    await tester.pumpWidget(app(annotator(AnnotateSpace(api), _calls(), mobile: false), touch: false));
    await settle(tester);
    await _marked(tester);
    const c = TapColors.light;
    final box = find.descendant(of: label('第 1 处要怎么改'), matching: find.byType(AnimatedContainer));
    BoxDecoration decoration() => tester.widget<AnimatedContainer>(box).decoration! as BoxDecoration;
    // 網頁端的 1px 框、8px 圓角在電腦上乘 desktopPx（整個畫面再放大 14/13，畫出來是 1、8）。
    expect(decoration().color, c.bg);
    expect(decoration().border, Border.all(color: c.border, width: desktopPx));
    expect(decoration().borderRadius, BorderRadius.circular(TapSizes.radiusSm * desktopPx));
    expect(decoration().boxShadow, isEmpty);
    // 跟「要改什么」上面那種一般欄位一樣高：上下留白 8、框 1 加一行 14 的字（行高 21）。
    expect(tester.getRect(box).height, moreOrLessEquals(39, epsilon: 0.6));
    expect(find.descendant(of: box, matching: find.text('这里要怎么改（可不填）')), findsOneWidget);
    await tester.tap(box);
    await tester.pump();
    expect(decoration().border, Border.all(color: c.brand.withValues(alpha: 0.45), width: desktopPx));
    expect(decoration().boxShadow, [BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * desktopPx)]);
  });

  testWidgets('HTML 檔的標注（手機）：下面一條（做個記號、三種工具只有圖示、截圖、下一步），下一步照一張截圖後換到寫說明那一頁；'
      '返回预览回去接著標', (tester) async {
    size(tester, touch: true);
    final api = AnnotateApi();
    final calls = _calls();
    await tester.pumpWidget(app(annotator(AnnotateSpace(api), calls, mobile: true), touch: true));
    await settle(tester);
    expect(find.text('连接中…'), findsOneWidget);
    say(_ready);
    await tester.pump();
    expect(find.text('做个记号'), findsOneWidget);
    // C9 手機標注底欄改雙列：上方狀態行，下方三種工具與截圖靠左排起（[10,830]、[56,830]、[102,830]、[148,830]），
    // 「下一步」靠右 [313,830 79×36]。
    expect(tester.getRect(label('点元素')), rectMoreOrLessEquals(const Rect.fromLTWH(10, 830, 40, 36), epsilon: 1.5));
    expect(tester.getRect(label('截图')), rectMoreOrLessEquals(const Rect.fromLTWH(148, 830, 40, 36), epsilon: 1.5));
    expect(tester.getRect(label('下一步')), rectMoreOrLessEquals(const Rect.fromLTWH(313, 830, 79, 36), epsilon: 1.5));
    for (final pick in _picks.take(2)) {
      say({'type': 'picked', 'pick': pick});
      await tester.pump();
    }
    expect(find.text('已标 2 处'), findsOneWidget);
    await expectLater(find.byType(FileAnnotator), matchesGoldenFile('goldens/annotate_file_phone_bar.png'));
    await tester.tap(label('下一步'));
    await tester.pump();
    expect(told.last, {'tap': 'tap-bridge', 'type': 'capture'});
    say({'type': 'captured', 'image': png, 'mime': 'image/png', 'width': 402, 'height': 764, 'url': 'x'});
    await tester.pump();
    await tester.pump();
    // 等截圖解碼（Image.memory 是非同步的）。
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pump();
    expect(label('返回预览'), findsOneWidget);
    expect(label('标注好的预览截图'), findsOneWidget);
    // 寫說明這一頁：網頁藏起來（不卸掉，框還是同一個）。
    expect(frames, hasLength(1));
    await expectLater(find.byType(FileAnnotator), matchesGoldenFile('goldens/annotate_file_phone_write.png'));
    await tester.tap(label('返回预览'));
    await tester.pump();
    expect(find.text('已标 2 处'), findsOneWidget);
    expect(frames, hasLength(1));
  });

  testWidgets('截圖：腳本照這一屏後在圖上標，取消時留下原圖；不要截图拿掉；腳本截不成時寫原因、可以改成上傳', (tester) async {
    size(tester, touch: false);
    final api = AnnotateApi();
    final calls = _calls();
    await tester.pumpWidget(app(annotator(AnnotateSpace(api), calls, mobile: false), touch: false));
    await settle(tester);
    say(_ready);
    await tester.pump();
    await tester.tap(label('截图'));
    await tester.pump();
    say({'type': 'error', 'message': '截图失败'});
    await tester.pump();
    expect(find.text('截图失败。可以改成上传截图。'), findsOneWidget);
    debugPickShot = () async => (bytes: png, name: 'mine.png');
    await tester.tap(label('上传截图'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // 圖片標注打開了：按「取消」留下原圖。
    await tester.tap(find.text('取消').last);
    await tester.pump(const Duration(milliseconds: 400));
    expect(label('标注好的预览截图'), findsOneWidget);
    expect(FeedbackDrafts.shared.peek('file:s1:docs/report.html')?.shot?.auto, isNull);
    await tester.tap(label('不要截图'));
    await tester.pump();
    expect(label('标注好的预览截图'), findsNothing);
  });

  testWidgets('手機：HTML 檔的標注，下面那一條的報錯接在已標幾處後面', (tester) async {
    size(tester, touch: true);
    final api = AnnotateApi();
    final calls = _calls();
    await tester.pumpWidget(app(annotator(AnnotateSpace(api), calls, mobile: true), touch: true));
    await settle(tester);
    say(_ready);
    await tester.pump();
    for (final pick in _picks.take(2)) {
      say({'type': 'picked', 'pick': pick});
      await tester.pump();
    }
    say({'type': 'errors', 'list': _errors});
    await tester.pump();
    // 報錯接在已標幾處後面（「已标 2 处 · 2 条报错」）。
    expect(find.text('已标 2 处 · 2 条报错'), findsOneWidget);
  });

  testWidgets('電腦：HTML 檔的標注面板照滑鼠的尺寸', (tester) async {
    size(tester, touch: false);
    final api = AnnotateApi();
    final calls = _calls();
    await tester.pumpWidget(app(annotator(AnnotateSpace(api), calls, mobile: false), touch: false));
    await settle(tester);
    await _marked(tester);
    expect(UiScale.touchOf(tester.element(find.byType(FileAnnotator))), isFalse);
  });

  test('原生版開了標注的預覽：Origin 與外殼頁的來源是 App 連的那台', () {
    final api = Api('https://preview.example.com');
    expect(bridgeHeaders(api), {'Origin': 'https://preview.example.com'});
    expect(bridgeShellOrigin(Api('http://127.0.0.1:18095')), 'http://127.0.0.1:18095');
  });
}
