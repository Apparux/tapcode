// 文件預覽的「下载」（pages/session/files_panel.dart）：右側欄「文件」與手機上推入的預覽頁，每一種預覽（網頁、
// PDF、Markdown、圖片、不能預覽的、超過預覽上限的）上面那一列都有「下载」；按了向後端換一個下載用的網址（`download: true`），
// 交給平台（platform/file_download.dart，這裡換成假的）。Mac 存好後提示「已保存至 下载」與「在访达中显示」，失敗時「下载失败：…」，
// 下載中是「正在下载…」、按不下。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/transport.dart' show ServerTransport;
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/pages/session/files_panel.dart' show FilePreview, showFilePreviewSheet;
import 'package:tap_code/pages/session/inspector.dart';
import 'package:tap_code/platform/file_download.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show TapTextButton;
import 'package:tap_code/ui/web_frame.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'inspector_test.dart' show desktopView, desktopWrap, events, session, wrap;

/// 測試用的檔案：種類、類型與內容（預覽讀得到的圖與文字）。
final _files = <String, ({String kind, String mime, List<int> bytes})>{
  'report.html': (kind: 'html', mime: 'text/html; charset=utf-8', bytes: utf8.encode('<p>报告</p>')),
  'report.pdf': (kind: 'pdf', mime: 'application/pdf', bytes: utf8.encode('%PDF-1.4\n%%EOF\n')),
  '说明.md': (kind: 'text', mime: 'text/plain; charset=utf-8', bytes: utf8.encode('# 说明\n\n第一段。\n')),
  'shot.png': (kind: 'image', mime: 'image/png', bytes: File('test/fixtures/normal.png').readAsBytesSync()),
  'data.bin': (kind: 'other', mime: 'application/octet-stream', bytes: const [0, 1, 2, 3]),
  'big.mp4': (kind: 'other', mime: 'video/mp4', bytes: const [0]),
};

/// 假的後端：換預覽網址照檔名回答；`big.mp4` 超過預覽的上限（413），下載不限大小。[missing] 的檔案下載時回「文件不存在」。
class _Api extends Api {
  _Api() : super('http://fake');

  final requests = <(String, Object?)>[];
  String? missing;

  Future<T> _call<T>(String method, String path, [Object? body]) async {
    if (path.endsWith('/preview') && body is Map) {
      requests.add((path, body));
      final name = (body['path'] as String).split('/').last;
      final download = body['download'] == true;
      if (download && name == missing) throw const ApiError('文件不存在', 404);
      if (!download && name == 'big.mp4') throw const ApiError('文件超过 20 MB，无法预览', 413);
      final file = _files[name]!;
      return {
        'kind': file.kind,
        'url': '/api/v1/preview/${download ? 'd1' : 'n1'}/${Uri.encodeComponent(name)}',
        'size': name == 'big.mp4' ? 30 * 1024 * 1024 : file.bytes.length,
        'name': name,
        'mime': file.mime,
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

/// 假的平台動作：記下交給它的網址、檔名、類型與按鈕的位置；[hold] 給了就等它，[failure] 給了就丟出。
class _Downloader implements FileDownloader {
  final calls = <({Uri url, String name, String? mime, Rect? origin})>[];
  final revealed = <String>[];
  Completer<void>? hold;
  Object? failure;
  DownloadOutcome outcome = const DownloadOutcome(DownloadDone.browser);

  @override
  String? revealLabel;

  @override
  Future<DownloadOutcome> download(
    Uri url, {
    required String name,
    String? mime,
    Rect? origin,
    required ServerTransport transport,
  }) async {
    calls.add((url: url, name: name, mime: mime, origin: origin));
    await hold?.future;
    if (failure != null) throw failure!;
    return outcome;
  }

  @override
  Future<void> reveal(String path) async => revealed.add(path);
}

/// 預覽網址的內容（圖與文字由面板自己讀）。
Future<http.Response> _serve(http.Request request) async {
  final file = _files[Uri.decodeComponent(request.url.pathSegments.last)];
  if (file == null) return http.Response('', 404);
  return http.Response.bytes(file.bytes, 200, headers: {'content-type': file.mime});
}

/// 讀內容、量圖的寬高要在真的時間裡跑。
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 上面那一列的「下载」。
Finder get _button => find.widgetWithText(TapTextButton, '下载');

late _Downloader _downloader;

void main() {
  setUp(() {
    clearInspectorViews();
    _downloader = _Downloader();
    debugFileDownloader = _downloader;
    debugFrameBuilder = (spec) => const ColoredBox(color: Color(0xffffffff));
  });
  tearDown(() {
    debugFileDownloader = null;
    debugFrameBuilder = null;
  });

  Widget preview(_Space space, String path) => wrap(
    Builder(
      builder: (context) => ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: FilePreview(space: space, session: 's1', path: path),
      ),
    ),
    Brightness.light,
  );

  testWidgets('每一種預覽都有「下载」：按了換一個下載用的網址，原檔交給平台（網址、檔名、類型、按鈕的位置）', (tester) async {
    await phone(tester);
    await http.runWithClient(() async {
      for (final name in ['report.html', 'report.pdf', '说明.md', 'shot.png', 'data.bin', 'big.mp4']) {
        final api = _Api();
        await tester.pumpWidget(preview(_Space(api), name));
        await _settle(tester);
        expect(_button, findsOneWidget, reason: name);
        // 有名稱給無障礙（照名稱找得到、是按鈕）。
        expect(
          find.semantics.byLabel('下载').evaluate().single,
          isSemantics(isButton: true, isEnabled: true, label: '下载'),
          reason: name,
        );
        await tester.tap(_button);
        await _settle(tester);
        expect(api.requests.last.$1, '/sessions/s1/preview', reason: name);
        expect(api.requests.last.$2, {'path': name, 'download': true}, reason: name);
        final call = _downloader.calls.last;
        expect(call.url, Uri.parse('http://fake/api/v1/preview/d1/${Uri.encodeComponent(name)}'), reason: name);
        expect(call.name, name);
        // 類型不帶 charset。
        expect(call.mime, _files[name]!.mime.split(';').first, reason: name);
        expect(call.origin, tester.getRect(_button), reason: name);
        await tester.pumpWidget(const SizedBox());
      }
      expect(_downloader.calls, hasLength(6));
    }, () => MockClient(_serve));
  });

  testWidgets('檔案超過預覽的上限：寫明預覽不了，上面那一列仍有「下载」', (tester) async {
    await phone(tester);
    final api = _Api();
    await tester.pumpWidget(preview(_Space(api), 'big.mp4'));
    await _settle(tester);
    expect(find.text('文件超过 20 MB，无法预览'), findsOneWidget);
    await tester.tap(_button);
    await _settle(tester);
    expect(_downloader.calls.single.name, 'big.mp4');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('下載中是「正在下载…」、按不下；失敗時提示「下载失败：…」，之後可以再按', (tester) async {
    await phone(tester);
    await http.runWithClient(() async {
      final api = _Api();
      await tester.pumpWidget(preview(_Space(api), '说明.md'));
      await _settle(tester);
      _downloader
        ..hold = Completer<void>()
        ..failure = const DownloadError('没有权限写入「下载」文件夹');
      await tester.tap(_button);
      await _settle(tester);
      expect(_button, findsNothing);
      final busy = find.widgetWithText(TapTextButton, '正在下载…');
      expect(busy, findsOneWidget);
      expect(tester.widget<TapTextButton>(busy).busy, isTrue);
      expect(tester.widget<TapTextButton>(busy).onPressed, isNull);
      await tester.tap(busy, warnIfMissed: false);
      await _settle(tester);
      expect(_downloader.calls, hasLength(1));

      _downloader.hold!.complete();
      await _settle(tester);
      expect(find.text('下载失败：没有权限写入「下载」文件夹'), findsOneWidget);
      expect(_button, findsOneWidget);

      // 換下載網址就失敗（檔案已刪除）：照後端的原因。
      api.missing = '说明.md';
      _downloader.failure = null;
      await tester.tap(_button);
      await _settle(tester);
      expect(find.text('下载失败：文件不存在'), findsOneWidget);
      expect(_downloader.calls, hasLength(1));
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpWidget(const SizedBox());
    }, () => MockClient(_serve));
  });

  testWidgets('Mac：存好後提示「已保存至 下载」與檔名，「在访达中显示」交給 Finder', (tester) async {
    desktopView(tester);
    await http.runWithClient(() async {
      _downloader
        ..outcome = const DownloadOutcome(DownloadDone.saved, '/Users/me/Downloads/说明 2.md')
        ..revealLabel = '在访达中显示';
      final h = _Inspector('说明.md');
      await tester.pumpWidget(h.desktop());
      await _settle(tester);
      await tester.tap(_button);
      await _settle(tester);
      expect(find.text('已保存至 下载'), findsOneWidget);
      expect(find.text('说明 2.md'), findsOneWidget);
      await tester.tap(find.text('在访达中显示'));
      await _settle(tester);
      expect(_downloader.revealed, ['/Users/me/Downloads/说明 2.md']);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpWidget(const SizedBox());
    }, () => MockClient(_serve));
  });

  testWidgets('網頁版、iPhone：交給瀏覽器或分享面板，不另外提示', (tester) async {
    await phone(tester);
    await http.runWithClient(() async {
      for (final done in [DownloadDone.browser, DownloadDone.shared, DownloadDone.cancelled]) {
        _downloader.outcome = DownloadOutcome(done);
        await tester.pumpWidget(preview(_Space(_Api()), 'shot.png'));
        await _settle(tester);
        await tester.tap(_button);
        await _settle(tester);
        expect(find.textContaining('已保存'), findsNothing);
        expect(find.textContaining('下载失败'), findsNothing);
        expect(_button, findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      }
    }, () => MockClient(_serve));
  });

  testWidgets('最窄的右側欄（320）與小的手機（320 寬）：三顆按鈕都在畫面裡，大小讓出來、不超出', (tester) async {
    await http.runWithClient(() async {
      // 電腦：會話區只有 700 時預覽的卡片是最窄的 320，大小與三顆按鈕（在新窗口打开、下载、编辑）擠在一列。
      desktopView(tester);
      await tester.pumpWidget(_Inspector('说明.md', room: 700).desktop());
      await _settle(tester);
      expect(tester.takeException(), isNull);
      final panel = tester.getRect(find.byType(InspectorPanel));
      expect(panel.width, lessThan(360));
      for (final label in ['在新窗口打开', '下载', '编辑']) {
        final rect = tester.getRect(find.widgetWithText(TapTextButton, label));
        expect(rect.left, greaterThan(panel.left), reason: label);
        expect(rect.right, lessThanOrEqualTo(panel.right), reason: label);
      }
      await tester.pumpWidget(const SizedBox());

      // 手機：320 寬的那一頁（左右留 20，上面那一列寫目錄）。
      tester.view.physicalSize = const Size(320 * 3, 640 * 3);
      tester.view.devicePixelRatio = 3;
      final space = _Space(_Api());
      await tester.pumpWidget(
        wrap(
          Builder(
            builder: (context) => GestureDetector(
              onTap: () => showFilePreviewSheet(context, space: space, session: 's1', path: 'docs/很长的目录名称/说明.md'),
              child: const Text('打开'),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      for (final label in ['在新窗口打开', '下载', '编辑']) {
        final rect = tester.getRect(find.widgetWithText(TapTextButton, label));
        expect(rect.left, greaterThanOrEqualTo(0), reason: label);
        expect(rect.right, lessThanOrEqualTo(320), reason: label);
      }
      await tester.pumpWidget(const SizedBox());
    }, () => MockClient(_serve));
  });

  testWidgets('手機：右側欄「文件」與對話裡點檔案推入的那一頁都有「下载」', (tester) async {
    await phone(tester);
    await http.runWithClient(() async {
      final h = _Inspector('report.html');
      await tester.pumpWidget(h.mobile());
      await _settle(tester);
      expect(_button, findsOneWidget);
      await tester.tap(_button);
      await _settle(tester);
      expect(_downloader.calls.single.name, 'report.html');

      final space = _Space(_Api());
      await tester.pumpWidget(
        wrap(
          Builder(
            builder: (context) => GestureDetector(
              onTap: () => showFilePreviewSheet(context, space: space, session: 's1', path: '说明.md'),
              child: const Text('打开'),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _settle(tester);
      expect(_button, findsOneWidget);
      await tester.tap(_button);
      await _settle(tester);
      expect(_downloader.calls.last.name, '说明.md');
      await tester.pumpWidget(const SizedBox());
    }, () => MockClient(_serve));
  });
}

/// 右側欄「文件」打開某個檔案（手機推入的那一頁、電腦上並排的那一欄）。
class _Inspector {
  _Inspector(String file, {this.room = 1008})
    : view = ValueNotifier(defaultView.patch(tab: InspectorTab.files, file: FileTarget.file(file)));

  final space = _Space(_Api());
  final ValueNotifier<InspectorView> view;

  /// 會話區的寬（電腦）：窄的時候預覽的卡片是最窄的 320。
  final double room;

  InspectorData get data =>
      InspectorData(space: space, session: session, onMissing: (_) {}, feed: Fixed(events), available: true);

  Widget mobile() => wrap(
    Builder(
      builder: (context) => ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: Inspector(data: data, view: view, sheet: true, onClose: () {}),
      ),
    ),
    Brightness.light,
  );

  Widget desktop() => desktopWrap(
    Builder(
      builder: (context) => ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: Align(
          alignment: Alignment.centerRight,
          child: InspectorPanel(data: data, view: view, room: room, floating: false, onClose: () {}),
        ),
      ),
    ),
    Brightness.light,
  );
}
