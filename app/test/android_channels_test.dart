// Android 的原生功能（android/app/src/main/kotlin/com/tapcode/client/ 的 Speech、PasteFiles，與 lib/platform/frame_native.dart
// 的 WebView 設定）：
// 1. 朗讀（`tap-code/speech`）：Android 也經平台通道念，格式跟 iOS、macOS 一樣；原生回錯誤（沒有文字轉語音引擎、沒有中文
//    語音）時傳回 false；只認正在念的那一段的 `done`。
// 2. 剪貼簿（`tap-code/paste` 的 `read`）：原生交來的是 Android 的 MIME 類型清單；截圖、相簿的圖片、PDF 上傳，網頁複製的
//    圖文、純文字照常貼文字；太大的不帶內容、讀不了的帶原因。輸入卡按實體鍵盤的 Ctrl＋V 時問原生。
// 3. WebView：Android 的錯誤碼、白底與橫向捲動回報。
// 原生那邊是假的：照 Kotlin 那邊的格式回覆。
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/platform/frame_native.dart' show frameErrorIgnored, mobileFrame;
import 'package:tap_code/platform/paste_files.dart';
import 'package:tap_code/platform/speech.dart';
import 'package:webview_flutter/webview_flutter.dart' show WebResourceError;

import 'composer_test.dart' show Harness, phone;
import 'login_test.dart' show wrap;

const _speech = MethodChannel('tap-code/speech');
const _paste = MethodChannel('tap-code/paste');

/// 一張假的截圖（內容不重要，上傳的是位元組）。
final _png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);

/// Kotlin 的 PasteFiles.read 交來的格式。
Map<String, Object?> _clip(String text, List<String> types, List<Map<String, Object?>> files) => {
  'text': text,
  'types': types,
  'files': files,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(_speech, null);
    messenger.setMockMethodCallHandler(_paste, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    PasteFiles.reset();
  });

  group('朗讀', () {
    late List<MethodCall> calls;

    /// 原生的 `speak` 回錯誤（Kotlin 的 Speech：沒有引擎、沒有這個語言的語音）。
    PlatformException? failure;

    setUp(() {
      calls = [];
      failure = null;
      messenger.setMockMethodCallHandler(_speech, (call) async {
        calls.add(call);
        if (call.method == 'speak' && failure != null) throw failure!;
        return null;
      });
    });

    Future<void> finish(int id) => messenger.handlePlatformMessage(
      _speech.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall('done', id)),
      (_) {},
    );

    // 用一般的 test（真的非同步）：testWidgets 的假時鐘裡，平台訊息的回覆不會自己完成。
    test('Android 經平台通道念：帶文字、簡體中文與編號，只認正在念的那一段念完', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      var done = 0;
      final listening = Speech.done.listen((_) => done++);
      try {
        expect(await Speech.speak('一二三四'), isTrue);
        expect(await Speech.speak('五六七八'), isTrue);
        expect(calls.map((call) => call.method), ['speak', 'speak']);
        final first = calls[0].arguments as Map;
        final second = calls[1].arguments as Map;
        expect(first['text'], '一二三四');
        expect(second['language'], 'zh-CN');
        expect(second['id'] as int, greaterThan(first['id'] as int));

        // 換念第二段時第一段被停下：原生照樣回報，這一則不算。
        await finish(first['id'] as int);
        expect(done, 0);
        await finish(second['id'] as int);
        expect(done, 1);

        await Speech.stop();
        expect(calls.last.method, 'stop');
      } finally {
        await listening.cancel();
      }
    });

    test('Android 原生念不了（沒有文字轉語音引擎或中文語音）：傳回 false', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      failure = PlatformException(code: 'no_voice', message: '无法朗读');
      expect(await Speech.speak('一二三四'), isFalse);
      failure = PlatformException(code: 'unavailable', message: '无法朗读');
      expect(await Speech.speak('一二三四'), isFalse);
      // 下一次引擎好了照常念。
      failure = null;
      expect(await Speech.speak('一二三四'), isTrue);
      expect(calls.where((call) => call.method == 'speak'), hasLength(3));
    });
  });

  group('剪貼簿', () {
    late List<MethodCall> calls;
    Map<String, Object?>? clip;

    setUp(() {
      PasteFiles.reset();
      calls = [];
      clip = null;
      messenger.setMockMethodCallHandler(_paste, (call) async {
        calls.add(call);
        return call.method == 'read' ? clip : null;
      });
    });

    Future<List<PastedFile>> upload(Map<String, Object?> raw) async {
      clip = raw;
      final read = await PasteFiles.read();
      expect(read, isNotNull);
      return PasteFiles.filesToUpload(read!);
    }

    test('截圖、相簿的圖片、PDF 上傳；名稱、類型與內容照原生給的', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final shot = await upload(
        _clip(
          '',
          const ['image/png'],
          [
            {'name': 'Screenshot_20261216.png', 'type': 'image/png', 'data': _png},
          ],
        ),
      );
      expect(shot.single.name, 'Screenshot_20261216.png');
      expect(shot.single.type, 'image/png');
      expect(shot.single.bytes, _png);

      // 相簿的 HEIC 由原生轉成 PNG、換掉副檔名。
      final photo = await upload(
        _clip(
          '',
          const ['image/heic'],
          [
            {'name': 'IMG_0001.png', 'type': 'image/png', 'data': _png},
          ],
        ),
      );
      expect(photo.single.name, 'IMG_0001.png');

      // 檔案管理員複製的 PDF：不是圖片，帶著檔名文字也上傳。
      final pdf = await upload(
        _clip(
          'report.pdf',
          const ['application/pdf'],
          [
            {'name': 'report.pdf', 'type': 'application/pdf', 'data': _png},
          ],
        ),
      );
      expect(pdf.single.type, 'application/pdf');
      expect(calls.map((call) => call.method), everyElement('read'));
    });

    test('Chrome 複製的圖片（PNG 加 HTML、沒有文字）上傳；網頁上連文字一起複製的圖文貼文字', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final image = await upload(
        _clip(
          '',
          const ['text/html', 'image/png'],
          [
            {'name': 'image.png', 'type': 'image/png', 'data': _png},
          ],
        ),
      );
      expect(image, hasLength(1));

      final rich = await upload(
        _clip(
          '一段文字',
          const ['text/plain', 'text/html', 'image/png'],
          [
            {'name': 'image.png', 'type': 'image/png', 'data': _png},
          ],
        ),
      );
      expect(rich, isEmpty);

      // 圖片加上它的網址（text/uri-list）：上傳圖片，不貼網址。
      final linked = await upload(
        _clip(
          'https://example.com/a.png',
          const ['text/uri-list', 'image/png'],
          [
            {'name': 'a.png', 'type': 'image/png', 'data': _png},
          ],
        ),
      );
      expect(linked, hasLength(1));
    });

    test('只有文字時原生交回空的：照常貼文字', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final files = await upload({'text': '', 'files': const <Object?>[]});
      expect(files, isEmpty);
    });

    test('太大的不帶內容；讀不了的帶原因', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final files = await upload(
        _clip(
          '',
          const ['video/mp4', 'image/jpeg'],
          [
            {'name': 'movie.mp4', 'type': 'video/mp4'},
            {'name': 'image.jpg', 'type': 'image/jpeg', 'error': '无法读取剪贴板里的文件'},
          ],
        ),
      );
      expect(files, hasLength(2));
      expect(files[0].bytes, isNull);
      expect(files[0].error, isNull);
      expect(files[1].bytes, isNull);
      expect(files[1].error, '无法读取剪贴板里的文件');
    });

    testWidgets('輸入卡按 Ctrl＋V：剪貼簿有截圖時上傳，只有文字時照常貼上', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      var clipboardText = '';
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        return switch (call.method) {
          'Clipboard.getData' => {'text': clipboardText},
          'Clipboard.hasStrings' => {'value': clipboardText.isNotEmpty},
          _ => null,
        };
      });
      Future<void> controlV() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        await tester.pump();
      }

      try {
        await phone(tester);
        final h = Harness();
        final pasted = <List<PastedFile>>[];
        await tester.pumpWidget(wrap(h.build(onPasteFiles: pasted.add), Brightness.light));
        await tester.tap(find.byType(CupertinoTextField));
        await tester.enterText(find.byType(CupertinoTextField), '看看');
        await tester.pump();

        clip = _clip(
          '',
          const ['image/png'],
          [
            {'name': 'Screenshot_20261216.png', 'type': 'image/png', 'data': _png},
          ],
        );
        await controlV();
        expect(calls.map((call) => call.method), contains('read'));
        expect(pasted.single.single.name, 'Screenshot_20261216.png');
        expect(h.controller.text, '看看');

        clipboardText = '一段';
        clip = {'text': '', 'files': const <Object?>[]};
        await controlV();
        expect(pasted, hasLength(1));
        expect(h.controller.text, '看看一段');
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('WebView', () {
    WebResourceError error(int code, String description) =>
        WebResourceError(errorCode: code, description: description, isForMainFrame: true);

    test('Android：被打斷的載入不算失敗，找不到主機、連不上、不允許明文照實告訴上層', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(frameErrorIgnored(error(-1, 'net::ERR_ABORTED')), isTrue);
      expect(frameErrorIgnored(error(-1, 'net::ERR_CLEARTEXT_NOT_PERMITTED')), isFalse);
      expect(frameErrorIgnored(error(-2, 'net::ERR_NAME_NOT_RESOLVED')), isFalse);
      expect(frameErrorIgnored(error(-6, 'net::ERR_CONNECTION_REFUSED')), isFalse);
      expect(frameErrorIgnored(error(-8, 'net::ERR_TIMED_OUT')), isFalse);
    });

    test('iOS、macOS 照 WebKit 的錯誤碼', () {
      for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
        debugDefaultTargetPlatformOverride = platform;
        expect(frameErrorIgnored(error(-999, '已取消')), isTrue, reason: '$platform');
        expect(frameErrorIgnored(error(102, 'Frame load interrupted')), isTrue, reason: '$platform');
        expect(frameErrorIgnored(error(-1003, '找不到主机')), isFalse, reason: '$platform');
        // 只有 Android 看說明裡的 net::ERR_ABORTED。
        expect(frameErrorIgnored(error(-1, 'net::ERR_ABORTED')), isFalse, reason: '$platform');
      }
    });

    test('白底與橫向捲動回報：iOS、Android 有，桌面沒有', () {
      final expected = {
        TargetPlatform.android: true,
        TargetPlatform.iOS: true,
        TargetPlatform.macOS: false,
        TargetPlatform.windows: false,
        TargetPlatform.linux: false,
      };
      for (final MapEntry(key: platform, value: mobile) in expected.entries) {
        debugDefaultTargetPlatformOverride = platform;
        expect(mobileFrame, mobile, reason: '$platform');
      }
    });
  });
}
