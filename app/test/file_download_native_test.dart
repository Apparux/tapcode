// 原生版「下载」的那一步（platform/file_download_native.dart）與檔名的規則（logic/file_download.dart）：Mac 串流寫進「下载」、
// 檔名重複時照 Finder 加編號、沒寫完的不留下；iPhone 寫進暫存、交給分享面板，面板收起後刪掉。「下载」資料夾、暫存資料夾、
// 分享面板與連線都換成測試自己的。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:share_plus/share_plus.dart';
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/api/transport.dart' show ServerTransport, TransportError, transportMessages;
import 'package:tap_code/logic/file_download.dart';
import 'package:tap_code/platform/file_download_native.dart';

final _url = Uri.parse('http://fake/api/v1/preview/d1/%E8%AF%B4%E6%98%8E.md');
final _body = utf8.encode('# 说明\n\n${'第一段。' * 20000}\n');

/// 回下載的內容，分成好幾段送（串流寫檔）。
http.Client _serving([List<int>? body]) => MockClient.streaming((request, _) async {
  final bytes = body ?? _body;
  final chunks = [
    for (var at = 0; at < bytes.length; at += 4096) bytes.sublist(at, (at + 4096).clamp(0, bytes.length)),
  ];
  return http.StreamedResponse(Stream.fromIterable(chunks), 200, contentLength: bytes.length);
});

/// 資料夾裡的檔名（含點開頭的）。
List<String> _names(Directory folder) => [for (final entry in folder.listSync()) entry.path.split('/').last]..sort();

void main() {
  group('檔名', () {
    test('重複時照 Finder「保留两者」加編號', () {
      expect(numberedName('说明.md', 1), '说明.md');
      expect(numberedName('说明.md', 2), '说明 2.md');
      expect(numberedName('archive.tar.gz', 3), 'archive.tar 3.gz');
      expect(numberedName('Makefile', 2), 'Makefile 2');
      expect(numberedName('.env', 2), '.env 2');
      expect(numberedName('trailing.', 2), 'trailing. 2');
    });

    test('存檔用的名稱拿掉路徑分隔與控制字元', () {
      expect(safeFileName('报告 v2.md'), '报告 v2.md');
      expect(safeFileName('a/b\\c:d\ne.txt'), 'a_b_c_d_e.txt');
      expect(safeFileName('  '), 'download');
      expect(safeFileName('..'), 'download');
    });

    test('失敗的原因', () {
      expect(downloadFailure(const DownloadError('磁盘空间不足')), '磁盘空间不足');
      expect(downloadFailure(const ApiError('文件不存在', 404)), '文件不存在');
      expect(downloadFailure(http.ClientException('reset')), '无法连接执行内核');
      // 連線層帶代碼的錯誤照第 6 節的文案；沒有代碼的照舊是連不上。
      expect(downloadFailure(TransportError.coded('pin_mismatch')), transportMessages['pin_mismatch']);
      expect(downloadFailure(TransportError('reset')), '无法连接执行内核');
    });
  });

  group('Mac：存進「下载」', () {
    late Directory downloads;
    setUp(() => downloads = Directory.systemTemp.createTempSync('tap-downloads-'));
    tearDown(() => downloads.deleteSync(recursive: true));

    NativeDownloader saver(http.Client Function() client) =>
        NativeDownloader(sharing: false, downloads: () async => downloads, client: client);

    test('串流寫成原檔，檔名重複時加編號，不留下暫存', () async {
      final first = await saver(_serving).download(_url, name: '说明.md', transport: ServerTransport.standard);
      expect(first.done, DownloadDone.saved);
      expect(first.path, '${downloads.path}/说明.md');
      expect(File(first.path!).readAsBytesSync(), _body);
      final second = await saver(_serving).download(_url, name: '说明.md', transport: ServerTransport.standard);
      expect(second.path, '${downloads.path}/说明 2.md');
      // 同時兩個也不會拿到同一個名稱。
      final both = await Future.wait([
        saver(_serving).download(_url, name: '说明.md', transport: ServerTransport.standard),
        saver(_serving).download(_url, name: '说明.md', transport: ServerTransport.standard),
      ]);
      expect({for (final item in both) item.path}, {'${downloads.path}/说明 3.md', '${downloads.path}/说明 4.md'});
      expect(_names(downloads), ['说明 2.md', '说明 3.md', '说明 4.md', '说明.md']);
      for (final name in _names(downloads)) {
        expect(File('${downloads.path}/$name').readAsBytesSync(), _body, reason: name);
      }
    });

    test('後端回錯誤時照它的原因，不留下檔案', () async {
      final client = MockClient((request) async => http.Response.bytes(utf8.encode('预览链接不存在或已过期，请重新打开预览'), 404));
      await expectLater(
        saver(() => client).download(_url, name: '说明.md', transport: ServerTransport.standard),
        throwsA(isA<DownloadError>().having((error) => error.message, 'message', '预览链接不存在或已过期，请重新打开预览')),
      );
      expect(_names(downloads), isEmpty);
    });

    test('連線層帶代碼的錯誤照它的文案，不併成連不上', () async {
      final client = MockClient((request) async => throw TransportError.coded('needs_login'));
      await expectLater(
        saver(() => client).download(_url, name: '说明.md', transport: ServerTransport.standard),
        throwsA(isA<DownloadError>().having((error) => error.message, 'message', transportMessages['needs_login'])),
      );
      expect(_names(downloads), isEmpty);
    });

    test('中途斷線（收到的比 Content-Length 少）算失敗，不留下沒寫完的檔', () async {
      final client = MockClient.streaming(
        (request, _) async =>
            http.StreamedResponse(Stream.value(_body.sublist(0, 100)), 200, contentLength: _body.length),
      );
      await expectLater(
        saver(() => client).download(_url, name: '说明.md', transport: ServerTransport.standard),
        throwsA(isA<DownloadError>().having((error) => error.message, 'message', '连接中断，文件未下载完成')),
      );
      Stream<List<int>> cut() async* {
        yield _body.sublist(0, 100);
        throw http.ClientException('reset');
      }

      final broken = MockClient.streaming((request, _) async => http.StreamedResponse(cut(), 200));
      await expectLater(
        saver(() => broken).download(_url, name: '说明.md', transport: ServerTransport.standard),
        throwsA(isA<DownloadError>().having((error) => error.message, 'message', '连接中断，文件未下载完成')),
      );
      expect(_names(downloads), isEmpty);
    });

    test('沒有權限寫入「下载」時寫明到哪裡允許', () async {
      if (Platform.isWindows) return;
      final locked = Directory('${downloads.path}/locked')..createSync();
      Process.runSync('chmod', ['555', locked.path]);
      addTearDown(() => Process.runSync('chmod', ['755', locked.path]));
      // root 不受權限限制（build-01 以 root 跑）：照樣寫得進去時這一項不適用。
      final probe = File('${locked.path}/probe');
      try {
        probe.writeAsStringSync('x');
        probe.deleteSync();
        return;
      } on FileSystemException {
        // 寫不進去：接著驗。
      }
      final downloader = NativeDownloader(sharing: false, downloads: () async => locked, client: _serving);
      await expectLater(
        downloader.download(_url, name: '说明.md', transport: ServerTransport.standard),
        throwsA(isA<DownloadError>().having((error) => error.message, 'message', contains('没有权限写入「下载」文件夹'))),
      );
    });

    test('找不到「下载」資料夾', () async {
      final downloader = NativeDownloader(sharing: false, downloads: () async => null, client: _serving);
      await expectLater(
        downloader.download(_url, name: '说明.md', transport: ServerTransport.standard),
        throwsA(isA<DownloadError>().having((error) => error.message, 'message', '找不到「下载」文件夹')),
      );
    });
  });

  group('iPhone：交給分享面板', () {
    late Directory temporary;
    setUp(() => temporary = Directory.systemTemp.createTempSync('tap-share-'));
    tearDown(() => temporary.deleteSync(recursive: true));

    test('寫進暫存後打開分享面板（檔名、類型、按鈕的位置），面板收起後刪掉暫存', () async {
      final shared = <ShareParams>[];
      final contents = <List<int>>[];
      var status = ShareResultStatus.success;
      final downloader = NativeDownloader(
        sharing: true,
        temporary: () async => temporary,
        client: _serving,
        share: (params) async {
          shared.add(params);
          contents.add(File(params.files!.single.path).readAsBytesSync());
          return ShareResult('com.apple.DocumentManagerUICore.SaveToFiles', status);
        },
      );
      const origin = Rect.fromLTWH(300, 60, 80, 32);
      final done = await downloader.download(
        _url,
        name: '说明.md',
        mime: 'text/plain',
        origin: origin,
        transport: ServerTransport.standard,
      );
      expect(done.done, DownloadDone.shared);
      final file = shared.single.files!.single;
      expect(file.path.split('/').last, '说明.md');
      expect(file.mimeType, 'text/plain');
      expect(shared.single.sharePositionOrigin, origin);
      expect(contents.single, _body);
      expect(File(file.path).existsSync(), isFalse);
      expect(Directory('${temporary.path}/tap-code-downloads').listSync(), isEmpty);

      status = ShareResultStatus.dismissed;
      expect(
        (await downloader.download(_url, name: '说明.md', transport: ServerTransport.standard)).done,
        DownloadDone.cancelled,
      );
      expect(Directory('${temporary.path}/tap-code-downloads').listSync(), isEmpty);
    });

    test('下載失敗時不打開分享面板、不留下暫存', () async {
      var opened = false;
      final downloader = NativeDownloader(
        sharing: true,
        temporary: () async => temporary,
        client: () => MockClient((request) async => http.Response.bytes(utf8.encode('文件不存在'), 404)),
        share: (params) async {
          opened = true;
          return const ShareResult('', ShareResultStatus.success);
        },
      );
      await expectLater(
        downloader.download(_url, name: '说明.md', transport: ServerTransport.standard),
        throwsA(isA<DownloadError>()),
      );
      expect(opened, isFalse);
      expect(Directory('${temporary.path}/tap-code-downloads').listSync(), isEmpty);
    });
  });
}
