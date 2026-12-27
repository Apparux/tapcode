// 檔案預覽 Markdown 圖片顯示與連結跳轉的元件測試。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show TapGestureRecognizer;
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart' show SvgPicture;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/transport.dart';
import 'package:tap_code/logic/files.dart';
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/pages/session/chat_images.dart' show clearChatThumbCache;
import 'package:tap_code/pages/session/files_panel.dart'
    show FilePreview, FilePreviewController, FilesPanel, clearFileListings, showFilePreviewSheet;
import 'package:tap_code/pages/session/md_preview_image.dart' show MdPreviewImage;
import 'package:tap_code/platform/platform.dart' show TapSocket;
import 'package:tap_code/state/git_feed.dart' show GitFeed;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show Spinner;
import 'package:tap_code/ui/image_viewer.dart' show showImageViewer;
import 'package:tap_code/ui/markdown.dart' show MarkdownView;
import 'package:tap_code/ui/ui_scale.dart';

/// 有效的 1×1 PNG（紅色像素）。
final _png1x1 = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==',
);

/// 有效的 2×2 PNG（藍色像素），用來辨識快取清除後的重新載入。
final _png2x2 = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEElEQVR42mNkWPjfCAwMIAAAGk4D/a78o4QAAAAASUVORK5CYII=',
);

final _svgBytes = Uint8List.fromList(
  utf8.encode(
    '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="40"><rect width="80" height="40" fill="#2563eb"/></svg>',
  ),
);

class _FakeFile {
  const _FakeFile({required this.kind, required this.bytes, required this.mime, this.name});

  final String kind;
  final Uint8List bytes;
  final String mime;
  final String? name;
}

class _PreviewBackend {
  _PreviewBackend({Map<String, _FakeFile>? files, Set<String>? dirs, Set<String>? tooLarge, List<String>? treeFiles})
    : files = {...?files},
      dirs = {...?dirs},
      tooLarge = {...?tooLarge},
      treeFiles = [...?treeFiles];

  final Map<String, _FakeFile> files;
  final Set<String> dirs;
  final Set<String> tooLarge;
  final List<String> treeFiles;
  final List<String> requestedPreviewPaths = [];
  final List<String> fetchedUrls = [];
  var _tokenSeq = 0;
  final Map<String, _FakeFile> _served = {};
  Completer<void>? imageFetchGate;

  Object handleApi(String method, String path, Object? body) {
    if (method == 'GET' && path.endsWith('/git')) {
      return {'repo': true, 'files': const <Object>[]};
    }
    if (method == 'GET' && path.contains('/files')) {
      return {'files': treeFiles, 'truncated': false};
    }
    if (method == 'POST' && path.endsWith('/preview')) {
      final raw = (body as Map)['path'] as String;
      requestedPreviewPaths.add(raw);
      if (dirs.contains(raw)) {
        throw const ApiError('只能预览文件，不能预览文件夹或设备', 400);
      }
      if (tooLarge.contains(raw)) {
        throw const ApiError('文件超过 20 MB，无法预览', 413);
      }
      final file = files[raw];
      if (file == null) {
        throw const ApiError('文件不存在', 404);
      }
      final id = ++_tokenSeq;
      final urlPath = '/api/v1/preview/tok-$id/${Uri.encodeComponent(file.name ?? raw.split('/').last)}';
      _served[urlPath] = file;
      return {
        'kind': file.kind,
        'url': urlPath,
        'size': file.bytes.length,
        'name': file.name ?? raw.split('/').last,
        'mime': file.mime,
      };
    }
    throw ApiError('not found: $method $path', 404);
  }

  Future<http.Response> handleHttp(http.Request request) async {
    fetchedUrls.add('${request.url}');
    final file = _served[request.url.path];
    if (file != null) {
      if (file.kind == 'image' && imageFetchGate != null) {
        await imageFetchGate!.future;
      }
      return http.Response.bytes(file.bytes, 200, headers: {'content-type': file.mime});
    }
    if (request.url.host == 'cdn.example.invalid' && request.url.path == '/pic.png') {
      return http.Response.bytes(_png1x1, 200, headers: {'content-type': 'image/png'});
    }
    return http.Response('not found', 404);
  }
}

class _FakeApi extends Api {
  _FakeApi(this.backend) : super('http://fake', 't');

  final _PreviewBackend backend;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => backend.handleApi('GET', path, null) as T;

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async =>
      backend.handleApi('POST', path, body) as T;
}

class _FakeTransport extends ServerTransport {
  _FakeTransport(this.backend);

  final _PreviewBackend backend;

  @override
  http.Client client() => MockClient(backend.handleHttp);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request, {Duration? deadline}) => client().send(request);

  @override
  Future<TapSocket> socket(String url, Duration timeout) => throw UnimplementedError();

  @override
  Future<void> close() async {}
}

class _FakeSpace extends ServerSpace {
  _FakeSpace(this.backend)
    : _api = _FakeApi(backend),
      _transport = _FakeTransport(backend),
      super(const Server(id: 'srv-1', name: '测试机', address: 'http://fake', token: 't'));

  final _PreviewBackend backend;
  final _FakeApi _api;
  final _FakeTransport _transport;

  @override
  Api get api => _api;

  @override
  ServerTransport get transport => _transport;
}

_FakeFile _mdFile(String content, [String? name]) =>
    _FakeFile(kind: 'text', bytes: Uint8List.fromList(utf8.encode(content)), mime: 'text/markdown', name: name);

_FakeFile _textFile(String content, [String? name]) =>
    _FakeFile(kind: 'text', bytes: Uint8List.fromList(utf8.encode(content)), mime: 'text/plain', name: name);

_FakeFile _imgFile(Uint8List bytes, {String mime = 'image/png', String? name}) =>
    _FakeFile(kind: 'image', bytes: bytes, mime: mime, name: name);

Future<void> _mount(
  WidgetTester tester,
  Widget child, {
  Brightness brightness = Brightness.light,
  Size size = const Size(520, 760),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  final dark = brightness == Brightness.dark;
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      builder: (context, body) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: TapTheme(
          colors: dark ? TapColors.dark : TapColors.light,
          shadows: dark ? TapShadows.dark : TapShadows.light,
          dark: dark,
          child: UiScale(touch: size.width < 450, child: body ?? const SizedBox.shrink()),
        ),
      ),
      home: child,
    ),
  );
}

Future<void> _pumpAsync(WidgetTester tester, [int steps = 12]) async {
  for (var i = 0; i < steps; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void _tapSpan(WidgetTester tester, String label) {
  TapGestureRecognizer? found;
  for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
    rich.text.visitChildren((span) {
      if (span is TextSpan && span.text == label && span.recognizer is TapGestureRecognizer) {
        found = span.recognizer! as TapGestureRecognizer;
        return false;
      }
      return true;
    });
    if (found != null) break;
  }
  expect(found, isNotNull, reason: 'expected tappable span "$label"');
  found!.onTap!();
}

void main() {
  setUp(() {
    clearChatThumbCache();
    clearFileListings();
  });

  tearDown(() {
    clearChatThumbCache();
    clearFileListings();
  });

  testWidgets('Markdown 預覽載入相對、上層、含空格、SVG、HTML 與 data: 圖片，缺失與異常圖顯示明確原因', (tester) async {
    final dataUri = 'data:image/png;base64,${base64Encode(_png1x1)}';
    final backend = _PreviewBackend(
      files: {
        'docs/readme.md': _mdFile('''# 图片示例

![同目录图](./same.png)

![上层横幅](../assets/banner.png)

![空格图片](sub%20dir/photo%201.png)

![矢量图标](../assets/logo.svg)

![内嵌图]($dataUri)

<p align="center"><img src="../assets/banner.png" alt="居中图" width="120"></p>

![缺失图](missing.png)

![超大原图](huge.png)

![损坏图](broken.png)
'''),
        'docs/same.png': _imgFile(_png1x1),
        'assets/banner.png': _imgFile(_png1x1),
        'docs/sub dir/photo 1.png': _imgFile(_png1x1),
        'assets/logo.svg': _imgFile(_svgBytes, mime: 'image/svg+xml'),
        'docs/broken.png': _imgFile(Uint8List.fromList(utf8.encode('not an image'))),
      },
      tooLarge: {'docs/huge.png'},
    );
    final space = _FakeSpace(backend);
    addTearDown(space.dispose);

    await _mount(tester, FilePreview(space: space, session: 's1', path: 'docs/readme.md'));
    await _pumpAsync(tester, 25);

    // 視窗附近先載入，捲到底部才觸發尾端圖片的懶載入。
    final scrollCtrl = tester.widget<SingleChildScrollView>(find.byType(SingleChildScrollView).first).controller!;
    scrollCtrl.jumpTo(scrollCtrl.position.maxScrollExtent);
    await _pumpAsync(tester, 25);

    expect(
      backend.requestedPreviewPaths,
      containsAll([
        'docs/readme.md',
        'docs/same.png',
        'assets/banner.png',
        'docs/sub dir/photo 1.png',
        'assets/logo.svg',
        'docs/missing.png',
        'docs/huge.png',
        'docs/broken.png',
      ]),
    );

    // 正常點陣與 SVG 圖片已繪製（排除小圖示，確認 SVG 圖片有實際寬度）。
    expect(find.byType(Image), findsWidgets);
    expect(find.byWidgetPredicate((w) => w is SvgPicture && w.width != null && w.width! > 40), findsOneWidget);

    // 確認 <p align="center"><img ... width="120"></p> 實際置中。
    final centeredImg = find.bySemanticsLabel('查看图片：居中图');
    expect(centeredImg, findsOneWidget);
    final centeredRect = tester.getRect(centeredImg);
    final previewRect = tester.getRect(find.byType(FilePreview));
    expect((centeredRect.center.dx - previewRect.center.dx).abs(), lessThan(12));

    // 失敗圖片顯示說明文字、檔名與原因。
    expect(find.textContaining('缺失图'), findsWidgets);
    expect(find.textContaining('missing.png'), findsWidgets);
    expect(find.textContaining('找不到文件'), findsWidgets);

    expect(find.textContaining('超大原图'), findsWidgets);
    expect(find.textContaining('文件太大'), findsWidgets);

    expect(find.textContaining('损坏图'), findsWidgets);
    expect(find.textContaining('格式不支持'), findsWidgets);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('<picture> 照淺／深色主題切換來源圖片', (tester) async {
    final backend = _PreviewBackend(
      files: {
        'docs/theme.md': _mdFile('''
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="logo-dark.png">
  <img src="logo-light.png" alt="主题图标">
</picture>
'''),
        'docs/logo-light.png': _imgFile(_png1x1),
        'docs/logo-dark.png': _imgFile(_png2x2),
      },
    );
    final space = _FakeSpace(backend);
    addTearDown(space.dispose);

    await _mount(
      tester,
      FilePreview(space: space, session: 's1', path: 'docs/theme.md'),
      brightness: Brightness.dark,
    );
    await _pumpAsync(tester, 20);

    expect(backend.requestedPreviewPaths, contains('docs/logo-dark.png'));
    expect(backend.requestedPreviewPaths, isNot(contains('docs/logo-light.png')));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('點擊獨立圖片打開全螢幕檢視器；包在連結裡的圖片跟隨連結跳轉', (tester) async {
    final backend = _PreviewBackend(
      files: {
        'docs/a.md': _mdFile('''# 首页

![单独图片](pic.png)

[![带链接的图](pic.png)](target.md)
'''),
        'docs/pic.png': _imgFile(_png1x1),
        'docs/target.md': _mdFile('# 目标页面\n\n已跳转到这里。'),
      },
    );
    final space = _FakeSpace(backend);
    addTearDown(space.dispose);
    final controller = FilePreviewController();
    addTearDown(controller.dispose);

    await _mount(tester, FilePreview(space: space, session: 's1', path: 'docs/a.md', controller: controller));
    await _pumpAsync(tester, 20);

    // 確認兩張圖都有畫出來：第二張包在連結裡，點它應跳到 docs/target.md 而非打開檢視器。
    final linkedImg = find.bySemanticsLabel('带链接的图');
    expect(linkedImg, findsOneWidget);
    await tester.tap(linkedImg);
    await _pumpAsync(tester, 20);

    expect(controller.currentPath, 'docs/target.md');
    expect(find.textContaining('已跳转到这里', findRichText: true), findsOneWidget);

    // 返回後點獨立圖片，應打開圖片檢視器（按鈕標籤含「全屏查看」且有「关闭」）。
    await controller.popHistory();
    await _pumpAsync(tester, 20);
    expect(controller.currentPath, 'docs/a.md');

    final standaloneImg = find.bySemanticsLabel('查看图片：单独图片');
    expect(standaloneImg, findsOneWidget);
    await tester.tap(standaloneImg);
    await _pumpAsync(tester, 10);

    // showImageViewer 推入全螢幕檢視器（含「关闭」按鈕）。
    expect(find.bySemanticsLabel('关闭'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('关闭'));
    await _pumpAsync(tester, 10);

    await tester.pumpWidget(const SizedBox());
    expect(showImageViewer, isNotNull);
  });

  testWidgets('多層檔案連結跳轉、帶行號定位、返回還原原本捲動位置（電腦 FilesPanel）', (tester) async {
    final filler = List.generate(30, (i) => '这是第 ${i + 1} 段说明文字，用来撑开预览高度以验证滚动位置恢复。').join('\n\n');
    final codeLines = List.generate(40, (i) => 'const line${i + 1} = ${i + 1};').join('\n');
    final backend = _PreviewBackend(
      files: {
        'docs/start.md': _mdFile('# 起始文档\n\n$filler\n\n前往 [中间文档](mid.md) 或直接看 `../src/app.dart:12`。'),
        'docs/mid.md': _mdFile('# 中间文档\n\n查看源码 [应用入口](../src/app.dart#L12-L14)。'),
        'src/app.dart': _textFile(codeLines, 'app.dart'),
      },
      treeFiles: ['docs/start.md', 'docs/mid.md', 'src/app.dart'],
    );
    final space = _FakeSpace(backend);
    addTearDown(space.dispose);

    var view = const InspectorView(tab: InspectorTab.files, file: FileTarget.file('docs/start.md'));
    late StateSetter outerSet;
    await _mount(
      tester,
      StatefulBuilder(
        builder: (context, setState) {
          outerSet = setState;
          return FilesPanel(
            space: space,
            session: 's1',
            projectId: 'p1',
            projectName: '示例项目',
            files: null,
            view: view,
            sheet: false,
            onView: (patch) => outerSet(() => view = patch(view)),
          );
        },
      ),
      size: const Size(520, 480),
    );
    await _pumpAsync(tester, 20);

    // 捲到文件底部看到連結，記住當下捲動位置。
    final scrollable = find.byType(SingleChildScrollView).first;
    final scrollCtrl = tester.widget<SingleChildScrollView>(scrollable).controller!;
    expect(scrollCtrl.position.maxScrollExtent, greaterThan(300));
    scrollCtrl.jumpTo(scrollCtrl.position.maxScrollExtent);
    await tester.pump();
    final savedOffset = scrollCtrl.offset;
    expect(savedOffset, greaterThan(200));

    // 第 1 層跳轉：start.md → mid.md。
    _tapSpan(tester, '中间文档');
    await _pumpAsync(tester, 20);
    expect(find.text('mid.md'), findsOneWidget);
    expect(find.textContaining('应用入口', findRichText: true), findsOneWidget);

    // 第 2 層跳轉：mid.md → src/app.dart#L12-L14。
    _tapSpan(tester, '应用入口');
    await _pumpAsync(tester, 20);
    expect(find.text('app.dart'), findsOneWidget);
    expect(find.textContaining('第 12–14 行'), findsOneWidget);
    expect(find.text('const line12 = 12;'), findsOneWidget);

    // 返回第 1 次：回到 mid.md。
    await tester.tap(find.bySemanticsLabel('返回上一页'));
    await _pumpAsync(tester, 20);
    expect(find.text('mid.md'), findsOneWidget);

    // 返回第 2 次：回到 start.md 並還原原本的捲動位置。
    await tester.tap(find.bySemanticsLabel('返回上一页'));
    await _pumpAsync(tester, 20);
    expect(find.text('start.md'), findsOneWidget);
    expect(scrollCtrl.offset, moreOrLessEquals(savedOffset, epsilon: 2.0));

    // 點行內程式碼路徑也能直接打開並定位行號。
    _tapSpan(tester, '../src/app.dart:12');
    await _pumpAsync(tester, 20);
    expect(find.text('app.dart'), findsOneWidget);
    expect(find.textContaining('第 12 行'), findsOneWidget);

    // 返回 start.md，再點返回（此時標籤為「回到文件列表」）：回到檔案樹。
    await tester.tap(find.bySemanticsLabel('返回上一页'));
    await _pumpAsync(tester, 20);
    await tester.tap(find.bySemanticsLabel('回到文件列表'));
    await _pumpAsync(tester, 10);
    expect(view.file, isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('同頁 #標題 與跨檔 #標題 錨點捲動定位（含中文與重複標題）', (tester) async {
    final filler = List.generate(25, (i) => '占位段落 ${i + 1}：確保目標標題位在目前可視區域之外。').join('\n\n');
    final backend = _PreviewBackend(
      files: {
        'docs/guide.md': _mdFile('''# 指南

跳到 [细节说明](#细节说明) · [第二个重复](#重复标题-1) · [其他文档进阶](other.md#进阶配置)

$filler

## 重复标题

第一处重复。

## 细节说明

这里是目标章节内容。

$filler

## 重复标题

第二处重复内容。
'''),
        'docs/other.md': _mdFile('''# 其他文档

$filler

## 进阶配置

进阶配置的正文在这里。
'''),
      },
    );
    final space = _FakeSpace(backend);
    addTearDown(space.dispose);

    await _mount(
      tester,
      FilePreview(space: space, session: 's1', path: 'docs/guide.md'),
      size: const Size(480, 420),
    );
    await _pumpAsync(tester, 20);

    final scrollCtrl = tester.widget<SingleChildScrollView>(find.byType(SingleChildScrollView).first).controller!;
    expect(scrollCtrl.offset, 0);

    // 點擊同頁中文錨點「细节说明」。
    _tapSpan(tester, '细节说明');
    await _pumpAsync(tester, 10);
    final detailOffset = scrollCtrl.offset;
    expect(detailOffset, greaterThan(150));

    // 捲回頂部，點擊第二個重複標題「第二个重复」（#重复标题-1）。
    scrollCtrl.jumpTo(0);
    await tester.pump();
    _tapSpan(tester, '第二个重复');
    await _pumpAsync(tester, 10);
    expect(scrollCtrl.offset, greaterThan(detailOffset));

    // 捲回頂部，點擊跨檔錨點 other.md#进阶配置。
    scrollCtrl.jumpTo(0);
    await tester.pump();
    _tapSpan(tester, '其他文档进阶');
    await _pumpAsync(tester, 20);
    expect(find.textContaining('进阶配置的正文在这里', findRichText: true), findsOneWidget);
    expect(scrollCtrl.offset, greaterThan(150));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('資料夾連結在 FilesPanel 展開並高亮目錄；找不到檔案時留在原頁並顯示輕提示', (tester) async {
    final backend = _PreviewBackend(
      files: {
        'docs/index.md': _mdFile('查看 [资源目录](../assets/) 或 [不存在](nope.md)。'),
        'assets/banner.png': _imgFile(_png1x1),
      },
      dirs: {'assets'},
      treeFiles: ['docs/index.md', 'assets/banner.png'],
    );
    final space = _FakeSpace(backend);
    addTearDown(space.dispose);

    var view = const InspectorView(tab: InspectorTab.files, file: FileTarget.file('docs/index.md'));
    late StateSetter outerSet;
    await _mount(
      tester,
      StatefulBuilder(
        builder: (context, setState) {
          outerSet = setState;
          return FilesPanel(
            space: space,
            session: 's1',
            projectId: 'p1',
            projectName: '示例项目',
            files: null,
            view: view,
            sheet: false,
            onView: (patch) => outerSet(() => view = patch(view)),
          );
        },
      ),
    );
    await _pumpAsync(tester, 20);

    // 點不存在的檔案：留在原頁並顯示「找不到文件：docs/nope.md」。
    _tapSpan(tester, '不存在');
    await _pumpAsync(tester, 15);
    expect(view.file?.path, 'docs/index.md');
    expect(find.text('找不到文件：docs/nope.md'), findsOneWidget);

    // 點資料夾連結：回到檔案樹、展開 assets 目錄。
    _tapSpan(tester, '资源目录');
    await _pumpAsync(tester, 15);
    expect(view.file, isNull);
    expect(view.open, contains('assets'));
    expect(find.text('banner.png'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('手機單頁 showFilePreviewSheet 支援連結跳轉更新標題、逐層返回，點資料夾顯示「这是文件夹」', (tester) async {
    final backend = _PreviewBackend(
      files: {'docs/a.md': _mdFile('打开 [第二页](b.md) 或 [目录](../assets/)。'), 'docs/b.md': _mdFile('# 第二页内容\n\n来自链接。')},
      dirs: {'assets'},
    );
    final space = _FakeSpace(backend);
    addTearDown(space.dispose);

    late BuildContext hostContext;
    await _mount(
      tester,
      Builder(
        builder: (context) {
          hostContext = context;
          return const SizedBox.expand();
        },
      ),
      size: const Size(390, 780),
    );

    showFilePreviewSheet(hostContext, space: space, session: 's1', path: 'docs/a.md');
    await _pumpAsync(tester, 25);
    expect(find.text('a.md'), findsOneWidget);

    // 點資料夾連結：手機單頁沒有檔案樹，顯示「这是文件夹」。
    _tapSpan(tester, '目录');
    await _pumpAsync(tester, 15);
    expect(find.text('这是文件夹'), findsOneWidget);

    // 點第二頁連結：標題更新為 b.md。
    _tapSpan(tester, '第二页');
    await _pumpAsync(tester, 20);
    expect(find.text('b.md'), findsOneWidget);
    expect(find.textContaining('来自链接', findRichText: true), findsOneWidget);

    // 點返回鍵：先退回 a.md，不關閉整個單頁。
    await tester.tap(find.bySemanticsLabel('返回'));
    await _pumpAsync(tester, 20);
    expect(find.text('a.md'), findsOneWidget);

    // 再點返回鍵：關閉單頁。
    await tester.tap(find.bySemanticsLabel('返回'));
    await _pumpAsync(tester, 25);
    expect(find.text('a.md'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('計畫預覽照工作目錄解析圖片與檔案連結，返回回到計畫原捲動位置', (tester) async {
    final filler = List.generate(25, (i) => '计划步骤 ${i + 1} 的详细描述内容。').join('\n\n');
    final planText = '# 实施计划\n\n![架构图](assets/arch.png)\n\n$filler\n\n参考实现 [核心模块](src/core.dart#L5)。';
    final backend = _PreviewBackend(
      files: {
        'assets/arch.png': _imgFile(_png1x1),
        'src/core.dart': _textFile(List.generate(15, (i) => 'void fn${i + 1}() {}').join('\n'), 'core.dart'),
      },
      treeFiles: ['assets/arch.png', 'src/core.dart'],
    );
    final space = _FakeSpace(backend);
    addTearDown(space.dispose);

    final SessionFiles sessionFiles = (
      made: const <SessionFile>[],
      plans: <SessionPlan>[(key: 'plan-1', title: '实施计划', text: planText, at: null)],
    );
    var view = const InspectorView(tab: InspectorTab.files, file: FileTarget.plan('plan-1'));
    late StateSetter outerSet;
    await _mount(
      tester,
      StatefulBuilder(
        builder: (context, setState) {
          outerSet = setState;
          return FilesPanel(
            space: space,
            session: 's1',
            projectId: 'p1',
            projectName: '示例项目',
            files: sessionFiles,
            view: view,
            sheet: false,
            onView: (patch) => outerSet(() => view = patch(view)),
          );
        },
      ),
      size: const Size(520, 440),
    );
    await _pumpAsync(tester, 20);

    // 計畫裡的圖片照工作目錄讀取。
    expect(backend.requestedPreviewPaths, contains('assets/arch.png'));
    expect(find.byType(Image), findsOneWidget);

    // 捲到計畫底部後點檔案連結。
    final scrollCtrl = tester.widget<SingleChildScrollView>(find.byType(SingleChildScrollView).first).controller!;
    scrollCtrl.jumpTo(scrollCtrl.position.maxScrollExtent);
    await tester.pump();
    final savedPlanOffset = scrollCtrl.offset;
    expect(savedPlanOffset, greaterThan(150));

    _tapSpan(tester, '核心模块');
    await _pumpAsync(tester, 20);
    expect(find.text('core.dart'), findsOneWidget);
    expect(find.text('void fn5() {}'), findsOneWidget);

    // 點返回：回到計畫頁並還原捲動位置。
    await tester.tap(find.bySemanticsLabel('返回上一页'));
    await _pumpAsync(tester, 20);
    expect(view.file?.isPlan, isTrue);
    final restoredCtrl = tester.widget<SingleChildScrollView>(find.byType(SingleChildScrollView).first).controller!;
    expect(restoredCtrl.offset, moreOrLessEquals(savedPlanOffset, epsilon: 2.0));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('git revision 連續變動時背景重讀本機圖片不閃動、捲動位置與高度不跳、內容變更才替換、失敗保留舊圖', (tester) async {
    final svgV1 = Uint8List.fromList(
      utf8.encode(
        '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80"><rect width="120" height="80" fill="#2563eb"/></svg>',
      ),
    );
    final svgV2 = Uint8List.fromList(
      utf8.encode(
        '<svg xmlns="http://www.w3.org/2000/svg" width="140" height="80"><rect width="140" height="80" fill="#16a34a"/></svg>',
      ),
    );
    final dataUri = 'data:image/png;base64,${base64Encode(_png1x1)}';
    final topFiller = List.generate(16, (i) => '上方段落 ${i + 1}：用於捲到中間後驗證 git 變動不跳位。').join('\n\n');
    final bottomFiller = List.generate(22, (i) => '下方段落 ${i + 1}：確保尾端圖片位在視窗之外。').join('\n\n');
    final backend = _PreviewBackend(
      files: {
        'docs/live.md': _mdFile('''# 即時文件

$topFiller

![本机图表](live.svg)

![网络图](https://cdn.example.invalid/pic.png)

![内嵌图]($dataUri)

$bottomFiller

![远端底部图](bottom.png)
'''),
        'docs/live.svg': _imgFile(svgV1, mime: 'image/svg+xml', name: 'live.svg'),
        'docs/bottom.png': _imgFile(_png1x1, name: 'bottom.png'),
      },
      treeFiles: ['docs/live.md', 'docs/live.svg', 'docs/bottom.png'],
    );
    final space = _FakeSpace(backend);
    final git = GitFeed(space, 's1');
    addTearDown(() {
      git.dispose();
      space.dispose();
    });

    var view = const InspectorView(tab: InspectorTab.files, file: FileTarget.file('docs/live.md'));
    late StateSetter outerSet;
    await http.runWithClient(() async {
      await _mount(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            outerSet = setState;
            return FilesPanel(
              space: space,
              session: 's1',
              projectId: 'p1',
              projectName: '示例项目',
              files: null,
              git: git,
              view: view,
              sheet: false,
              onView: (patch) => outerSet(() => view = patch(view)),
            );
          },
        ),
        size: const Size(520, 480),
      );
      await _pumpAsync(tester, 20);

      // 捲到中間，使 docs/live.svg 進入視窗，並記錄初始捲動位置、圖片高度與 MarkdownView 實例。
      final scrollCtrl = tester.widget<SingleChildScrollView>(find.byType(SingleChildScrollView).first).controller!;
      scrollCtrl.jumpTo(scrollCtrl.position.maxScrollExtent * 0.45);
      await _pumpAsync(tester, 20);

      final liveImgFinder = find.bySemanticsLabel('查看图片：本机图表');
      expect(liveImgFinder, findsOneWidget);
      final initialScroll = scrollCtrl.offset;
      final initialRect = tester.getRect(liveImgFinder);
      final initialMdState = tester.state(find.byType(MarkdownView));
      final beforeLiveCount = backend.requestedPreviewPaths.where((p) => p == 'docs/live.svg').length;
      final beforeRemoteCount = backend.fetchedUrls.where((u) => u.contains('cdn.example.invalid')).length;
      expect(beforeLiveCount, 1);
      expect(beforeRemoteCount, 1);
      // 視窗外的 bottom.png 尚未讀取。
      expect(backend.requestedPreviewPaths.where((p) => p == 'docs/bottom.png'), isEmpty);

      // 1. 暫停背景圖片抓取，連續觸發 3 次 revision 變動：
      //    MarkdownView 不重建、畫面不出現佔位與轉圈、圖片高度與捲動位置完全不變，且只合併送出 1 次重讀。
      final gate1 = Completer<void>();
      backend.imageFetchGate = gate1;
      git.settle();
      git.settle();
      git.settle();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final liveWidgetFinder = find.byType(MdPreviewImage).first;
      expect(identical(tester.state(find.byType(MarkdownView)), initialMdState), isTrue);
      expect(find.descendant(of: liveWidgetFinder, matching: find.byType(Spinner)), findsNothing);
      expect(find.descendant(of: liveWidgetFinder, matching: find.text('正在加载图片…')), findsNothing);
      expect(liveImgFinder, findsOneWidget);
      expect(tester.getRect(liveImgFinder).height, moreOrLessEquals(initialRect.height, epsilon: 0.5));
      expect(scrollCtrl.offset, moreOrLessEquals(initialScroll, epsilon: 0.5));
      // 3 次連續變動在 2 秒冷卻內合併為 1 次重讀，且視窗外圖片與網路圖片不重讀。
      expect(backend.requestedPreviewPaths.where((p) => p == 'docs/live.svg').length, beforeLiveCount + 1);
      expect(backend.fetchedUrls.where((u) => u.contains('cdn.example.invalid')).length, beforeRemoteCount);
      expect(backend.requestedPreviewPaths.where((p) => p == 'docs/bottom.png'), isEmpty);

      // 放行第 1 次背景重讀（內容相同）：高度與捲動位置不變。
      backend.imageFetchGate = null;
      gate1.complete();
      await _pumpAsync(tester, 12);
      expect(tester.getRect(liveImgFinder).height, moreOrLessEquals(initialRect.height, epsilon: 0.5));
      expect(scrollCtrl.offset, moreOrLessEquals(initialScroll, epsilon: 0.5));

      // 2. 替換檔案內容為 svgV2，推進 2 秒讓合併的尾端重讀執行：背景更新成新圖（無佔位）。
      backend.files['docs/live.svg'] = _imgFile(svgV2, mime: 'image/svg+xml', name: 'live.svg');
      await tester.pump(const Duration(seconds: 2));
      await _pumpAsync(tester, 12);
      expect(backend.requestedPreviewPaths.where((p) => p == 'docs/live.svg').length, beforeLiveCount + 2);
      expect(backend.fetchedUrls.where((u) => u.contains('cdn.example.invalid')).length, beforeRemoteCount);
      expect(find.descendant(of: liveWidgetFinder, matching: find.byType(Spinner)), findsNothing);
      expect(liveImgFinder, findsOneWidget);
      expect(scrollCtrl.offset, moreOrLessEquals(initialScroll, epsilon: 0.5));
      // 確認新圖已生效（寬度由 120 更新為 140，且高度與捲動位置不變）。
      expect(tester.getRect(liveImgFinder).width, greaterThan(initialRect.width + 10));
      expect(tester.getRect(liveImgFinder).height, moreOrLessEquals(initialRect.height, epsilon: 0.5));

      // 3. 刪除檔案模擬暫時讀不到（404），超過 2 秒再觸發 revision 變動：保留舊圖，不退回錯誤卡或佔位。
      backend.files.remove('docs/live.svg');
      await tester.pump(const Duration(seconds: 2));
      git.settle();
      await _pumpAsync(tester, 12);
      expect(backend.requestedPreviewPaths.where((p) => p == 'docs/live.svg').length, beforeLiveCount + 3);
      expect(liveImgFinder, findsOneWidget);
      expect(tester.getRect(liveImgFinder).width, greaterThan(initialRect.width + 10));
      expect(find.textContaining('找不到文件'), findsNothing);
      expect(find.descendant(of: liveWidgetFinder, matching: find.byType(Spinner)), findsNothing);
      expect(scrollCtrl.offset, moreOrLessEquals(initialScroll, epsilon: 0.5));

      await tester.pumpWidget(const SizedBox());
    }, () => MockClient(backend.handleHttp));
  });
}
