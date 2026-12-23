// 右側欄「文件」的圖片預覽（pages/session/files_panel.dart，網頁端 Preview.tsx 的 ImageView 與 preview.css 的
// `.preview-stage`、`.preview-image`）：圖照原本的像素大小放在格子底的框裡（放不下時照比例縮小、置中），上面那一列在大小
// 後面寫寬 × 高；點擊圖片全螢幕看，跟對話裡的圖片同一個檢視器（ui/image_viewer.dart）。電腦上圖片的游標是放大鏡，看圖裡
// 放大後是張開的手、拖動時是抓著的手。數字照網頁端在同一個測試後端量的（shot.png 640×360、clear.png 120×80）。
// SVG：照瀏覽器的 naturalWidth 畫、寫寬 × 高，看圖跟一般的圖一樣照原本的大小。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind, PointerScrollEvent;
import 'package:flutter/rendering.dart' show RendererBinding;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart' show SvgBytesLoader, SvgPicture;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/pages/session/files_panel.dart' show FilePreview;
import 'package:tap_code/pages/session/inspector.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'inspector_test.dart' show desktopView, desktopWrap, events, session, wrap;

final _files = {
  'shot.png': File('test/fixtures/normal.png').readAsBytesSync(),
  'clear.png': File('test/fixtures/clear.png').readAsBytesSync(),
  // SVG：寫明寬高的、只寫 viewBox 的（瀏覽器的 naturalWidth 是 150 × 150）、壞掉的。
  'pic.svg': Uint8List.fromList(
    utf8.encode(
      '<svg xmlns="http://www.w3.org/2000/svg" width="200" height="100" viewBox="0 0 200 100">'
      '<circle cx="100" cy="50" r="40" fill="#5b5bd6"/></svg>',
    ),
  ),
  'icon.svg': Uint8List.fromList(
    utf8.encode(
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10" fill="#e5484d"/></svg>',
    ),
  ),
  'broken.svg': Uint8List.fromList(utf8.encode('<svg xmlns="http://www.w3.org/2000/svg"><circle cx="1"')),
};

/// 假的後端：換預覽網址（POST /sessions/s1/preview）照路徑回圖片；檔案清單是空的。
class _Api extends Api {
  _Api() : super('http://fake');

  Future<T> _call<T>(String method, String path, [Object? body]) async {
    if (path.endsWith('/preview') && body is Map) {
      final name = body['path'] as String;
      return {
        'kind': 'image',
        'url': '/api/v1/preview/n1/$name',
        'size': _files[name]!.length,
        'name': name,
        'mime': name.endsWith('.svg') ? 'image/svg+xml' : 'image/png',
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

class _Harness {
  _Harness(String file) : view = ValueNotifier(defaultView.patch(tab: InspectorTab.files, file: FileTarget.file(file)));

  final api = _Api();
  late final space = _Space(api);
  final ValueNotifier<InspectorView> view;

  InspectorData get data =>
      InspectorData(space: space, session: session, onMissing: (_) {}, feed: Fixed(events), available: true);

  Widget mobile(Brightness brightness) => wrap(
    Builder(
      builder: (context) => DefaultTextStyle.merge(
        style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
        child: ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Inspector(data: data, view: view, sheet: true, onClose: () {}),
        ),
      ),
    ),
    brightness,
  );

  Widget desktop(Brightness brightness) => desktopWrap(
    Builder(
      builder: (context) => ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: Align(
          alignment: Alignment.centerRight,
          child: InspectorPanel(data: data, view: view, room: 1008, floating: false, onClose: () {}),
        ),
      ),
    ),
    brightness,
  );
}

/// 預覽網址的內容：照檔名回圖（測試的 binding 讓真的 HttpClient 一律回 400）。
Future<http.Response> _serve(http.Request request) async =>
    http.Response.bytes(_files[request.url.pathSegments.last]!, 200, headers: {'content-type': 'image/png'});

/// 讀圖、讀寬高與解碼要在真的時間裡跑；打開右側欄的動畫也走完。
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 一幀一幀往前推（看圖的轉場、縮放動畫）。
Future<void> _frames(WidgetTester tester, int ms) async {
  for (var i = 0; i < ms ~/ 20; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// 面板裡的那一顆（只包著圖的按鈕）。
final _open = find.bySemanticsLabel('全屏查看，可以缩放');

/// 從位元組畫的 SVG（圖示也是 SvgPicture，用字串畫）。
final _picture = find.byWidgetPredicate((widget) => widget is SvgPicture && widget.bytesLoader is SvgBytesLoader);

/// 看圖開著：看圖那一頁的名稱是檔名（手機上右側欄那一頁本身也有「关闭」，不能照關閉鍵找）。
bool _viewing() => find
    .byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.namesRoute == true && widget.properties.label == 'shot.png',
    )
    .evaluate()
    .isNotEmpty;

MouseCursor? _cursor() => RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1);

void main() {
  setUp(clearInspectorViews);

  for (final brightness in Brightness.values) {
    testWidgets('手機：圖照比例縮到面板的寬、寫寬 × 高；點擊後全屏看，名稱是檔名，Esc 關閉（${brightness.name}）', (tester) async {
      await http.runWithClient(() async {
        await phone(tester);
        final h = _Harness('shot.png');
        await tester.pumpWidget(h.mobile(brightness));
        await _settle(tester);
        expect(find.text('14 KB · 640 × 360'), findsOneWidget);
        // 網頁端（402 寬，右側欄那一頁 [1,0 401×874]）：框 [15,102 373×210.7]，圖（就是那一顆按鈕）[16,103 371×208.7]，
        // 左右各留 14 加 1 的框線。這裡的那一頁沒有左邊 1 的框線，寬 402。
        final pane = tester.getRect(find.byType(FilePreview));
        final image = tester.getRect(find.byType(Image));
        expect(image.left - pane.left, moreOrLessEquals(15, epsilon: 0.5));
        expect(pane.right - image.right, moreOrLessEquals(15, epsilon: 0.5));
        expect(image.height, moreOrLessEquals(image.width * 360 / 640, epsilon: 0.5));
        expect(image.top, moreOrLessEquals(103, epsilon: 0.5));
        expect(tester.getRect(_open), image);
        // 語意是一顆按鈕（網頁端 `<button aria-label>`），照語意點也打開（網頁版的語意層、VoiceOver 都是送這個動作）。
        expect(
          find.semantics.byLabel('全屏查看，可以缩放').evaluate().single,
          isSemantics(isButton: true, hasTapAction: true, label: '全屏查看，可以缩放'),
        );
        await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/file_image_${brightness.name}.png'));

        tester.semantics.tap(find.semantics.byLabel('全屏查看，可以缩放'));
        await _frames(tester, 300);
        await _settle(tester);
        expect(_viewing(), isTrue);
        // 跟對話裡的圖片同一個檢視器：402 寬的手機上寬撐滿，高照比例，上下置中。
        final full = tester.getRect(find.byType(Image).last);
        expect(full.width, 402);
        expect(full.height, closeTo(226.1, 0.1));
        if (brightness == Brightness.light) {
          await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/file_image_viewer.png'));
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _frames(tester, 400);
        expect(_viewing(), isFalse);
        expect(find.text('14 KB · 640 × 360'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      }, () => MockClient(_serve));
    });

    testWidgets('手機：透明的小圖照原本的大小置中，框至少 160 高，底是格子（${brightness.name}）', (tester) async {
      await http.runWithClient(() async {
        await phone(tester);
        final h = _Harness('clear.png');
        await tester.pumpWidget(h.mobile(brightness));
        await _settle(tester);
        expect(find.textContaining('120 × 80'), findsOneWidget);
        // 網頁端：框 [15,102 373×160]，圖 [141.5,142 120×80]（在框裡左右、上下置中）。
        final pane = tester.getRect(find.byType(FilePreview));
        final image = tester.getRect(find.byType(Image));
        expect(image.size, const Size(120, 80));
        expect(image.center.dx, moreOrLessEquals(pane.center.dx, epsilon: 0.5));
        expect(image.top, moreOrLessEquals(142, epsilon: 0.5));
        await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/file_image_clear_${brightness.name}.png'));
        await tester.pumpWidget(const SizedBox());
      }, () => MockClient(_serve));
    });

    testWidgets('手機：SVG 照瀏覽器原本的大小畫、寫寬 × 高；點擊後全屏看，跟一般的圖一樣照原本的大小（${brightness.name}）', (tester) async {
      await http.runWithClient(() async {
        await phone(tester);
        final h = _Harness('pic.svg');
        await tester.pumpWidget(h.mobile(brightness));
        await _settle(tester);
        // 網頁端的 img 畫得出 SVG（以前 App 寫「图片无法显示」）：寬高照 naturalWidth（200 × 100），在框裡置中。
        expect(find.textContaining(' · 200 × 100'), findsOneWidget);
        final pane = tester.getRect(find.byType(FilePreview));
        final image = tester.getRect(_picture);
        expect(image.size, const Size(200, 100));
        expect(image.center.dx, moreOrLessEquals(pane.center.dx, epsilon: 0.5));
        expect(tester.getRect(_open), image);
        await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/file_image_svg_${brightness.name}.png'));

        tester.semantics.tap(find.semantics.byLabel('全屏查看，可以缩放'));
        await _frames(tester, 300);
        await _settle(tester);
        // 看圖（網頁端 Preview.tsx 不給 vector、backdrop）：照原本的 200×100，畫面中央，沒有格子底。
        final full = tester.getRect(_picture.last);
        expect(full, rectMoreOrLessEquals(Rect.fromCenter(center: const Offset(201, 437), width: 200, height: 100)));
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _frames(tester, 400);
        await tester.pumpWidget(const SizedBox());
      }, () => MockClient(_serve));
    });

    testWidgets('手機：只寫 viewBox 的 SVG 照 150 × 150 畫（${brightness.name}）', (tester) async {
      await http.runWithClient(() async {
        await phone(tester);
        final h = _Harness('icon.svg');
        await tester.pumpWidget(h.mobile(brightness));
        await _settle(tester);
        // Chromium 的 naturalWidth：沒寫寬高時把 viewBox 的比例放進 300×150。網頁端面板裡這種圖畫成 0×0（`.preview-image`
        // 是縮到內容的按鈕，img 沒有原本的寬），App 照 naturalWidth 畫出來。
        expect(find.textContaining(' · 150 × 150'), findsOneWidget);
        expect(tester.getRect(_picture).size, const Size(150, 150));
        await tester.pumpWidget(const SizedBox());
      }, () => MockClient(_serve));
    });
  }

  testWidgets('手機：壞掉的 SVG 寫「图片无法显示」', (tester) async {
    await http.runWithClient(() async {
      await phone(tester);
      final h = _Harness('broken.svg');
      await tester.pumpWidget(h.mobile(Brightness.light));
      await _settle(tester);
      expect(find.textContaining('图片无法显示'), findsOneWidget);
      expect(_picture, findsNothing);
      await tester.pumpWidget(const SizedBox());
    }, () => MockClient(_serve));
  });

  for (final brightness in Brightness.values) {
    testWidgets('電腦：圖的游標是放大鏡，點擊後全屏看；看圖裡整張是放大鏡、放大後是張開的手、拖動時是抓著的手（${brightness.name}）', (tester) async {
      await http.runWithClient(() async {
        desktopView(tester);
        final h = _Harness('shot.png');
        await tester.pumpWidget(h.desktop(brightness));
        await _settle(tester);
        expect(find.text('14 KB · 640 × 360'), findsOneWidget);
        final image = tester.getRect(find.byType(Image));
        final panel = tester.getRect(find.byType(InspectorPanel));
        // 網頁端（1280×860，預覽時右側欄放寬到 448，[832,46]）：圖 [856,188 400×225]。
        expect(panel.width, moreOrLessEquals(448, epsilon: 1));
        expect(image.left - panel.left, moreOrLessEquals(856 - 832, epsilon: 0.5));
        expect(image.top - panel.top, moreOrLessEquals(188 - 46, epsilon: 0.5));
        expect(image.width, moreOrLessEquals(400, epsilon: 0.5));
        expect(image.height, moreOrLessEquals(225, epsilon: 0.5));
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/file_image_desktop_${brightness.name}.png'),
        );

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(400, 400));
        addTearDown(mouse.removePointer);
        await mouse.moveTo(image.center);
        await tester.pump();
        expect(_cursor(), SystemMouseCursors.zoomIn);
        // 框裡、圖的外面不是按鈕（網頁端的按鈕只包著圖）。
        await mouse.moveTo(Offset(image.center.dx, image.bottom + 40));
        await tester.pump();
        expect(_cursor(), isNot(SystemMouseCursors.zoomIn));

        await mouse.moveTo(image.center);
        await tester.pump();
        await mouse.down(image.center);
        await mouse.up();
        await _frames(tester, 300);
        await _settle(tester);
        expect(_viewing(), isTrue);
        // 電腦上原圖照網頁端的 CSS 像素放（1280×860 放得下 640×360），置中。
        final full = tester.getRect(find.byType(Image).last);
        expect(full, rectMoreOrLessEquals(Rect.fromCenter(center: const Offset(640, 430), width: 640, height: 360)));
        if (brightness == Brightness.light) {
          await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/file_image_viewer_desktop.png'));
        }
        await mouse.moveTo(const Offset(640, 430));
        await tester.pump();
        expect(_cursor(), SystemMouseCursors.zoomIn);
        // 滾輪放大：張開的手。
        await tester.sendEventToBinding(
          const PointerScrollEvent(
            device: 1,
            kind: PointerDeviceKind.mouse,
            position: Offset(640, 430),
            scrollDelta: Offset(0, -400),
          ),
        );
        await _frames(tester, 300);
        // 網頁端每捲 1 像素乘 e^0.0022：捲 400 放大到 241%（以前照 Flutter 的預設是 739%）。
        expect(find.text('241%'), findsOneWidget);
        await mouse.moveTo(const Offset(641, 431));
        await tester.pump();
        expect(_cursor(), SystemMouseCursors.grab);
        // 按著拖動：抓著的手；放開回到張開的手。
        await mouse.down(const Offset(641, 431));
        await mouse.moveTo(const Offset(661, 451));
        await mouse.moveTo(const Offset(681, 461));
        await tester.pump();
        expect(_cursor(), SystemMouseCursors.grabbing);
        await mouse.up();
        await _frames(tester, 100);
        expect(_cursor(), SystemMouseCursors.grab);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _frames(tester, 400);
        expect(_viewing(), isFalse);
        await tester.pumpWidget(const SizedBox());
      }, () => MockClient(_serve));
    });
  }
}
