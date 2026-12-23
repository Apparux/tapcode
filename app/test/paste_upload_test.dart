// 在輸入卡貼上截圖（對應網頁端 Composer.tsx 的 onPaste 與 SessionView 的 uploadFiles）：完整的會話頁按 Ctrl＋V
// （測試照 Android 的按鍵；Mac 是 ⌘V，見 paste_files_test.dart），剪貼簿裡的截圖存進專案（假後端記下上傳），引用接在草稿後面、
// 畫成「图片 1」的小膠囊；太大的檔案照後端的回應寫「文件太大」、不上傳。截圖照手機與電腦、淺色與深色。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/composer_pills.dart' show ComposerPill;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/platform/paste_files.dart';

import 'golden_tones.dart';
import 'takeover_layout_test.dart' show TakeoverHarness;

const _channel = MethodChannel('tap-code/paste');

/// 一張 40×30 的假截圖。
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
  setUpAll(() => HttpOverrides.global = null);
  setUp(PasteFiles.reset);
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    PasteFiles.reset();
  });

  for (final desktop in [false, true]) {
    for (final brightness in lightOnly) {
      final name = '${desktop ? 'desktop' : 'phone'}_${brightness.name}';
      testWidgets('貼上截圖：上傳之後引用接在草稿後面（${desktop ? '電腦' : '手機'}，${brightness.name}）', (tester) async {
        tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final png = (await tester.runAsync(_png))!;
        Map<String, Object?> clip = {
          'text': '',
          'files': [
            {'name': 'image.png', 'type': 'image/png', 'data': png},
          ],
        };
        messenger.setMockMethodCallHandler(_channel, (call) async => call.method == 'read' ? clip : null);
        final harness = await TakeoverHarness.start(tester);
        try {
          await tester.pumpWidget(harness.app(touch: !desktop, brightness: brightness));
          await harness.waitForControl(tester, true);
          await tester.tap(harness.field);
          await tester.enterText(harness.field, '看看这张截图');
          await tester.pump();
          Future<void> paste() async {
            await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
            await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
            await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
            for (var i = 0; i < 20; i++) {
              await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
              await tester.pump();
            }
          }

          await paste();
          final draft = harness.composer(tester).controller;
          expect(harness.api.uploads, hasLength(1));
          expect(harness.api.uploads.single.name, 'image.png');
          expect(harness.api.uploads.single.type, 'image/png');
          expect(harness.api.uploads.single.size, png.length);
          expect(draft.text, '看看这张截图 @.tap-code/uploads/image-1a2b3c.png ');
          expect(find.byType(ComposerPill), findsOneWidget);
          // 小膠囊的縮圖（剛上傳的內容）解碼、淡入；輸入卡的紫色外框淡入（200ms）。
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
          await tester.pump(const Duration(milliseconds: 300));
          await expectLater(find.byType(SessionScreen), matchesGoldenFile('goldens/paste_upload_$name.png'));
          if (!desktop && brightness == Brightness.light) {
            // 超過上傳上限（原生那邊沒讀內容）：照後端的回應寫「文件太大」，不上傳、草稿不動。
            clip = {
              'text': '',
              'files': [
                {'name': 'big.mov', 'type': 'video/quicktime'},
              ],
            };
            await paste();
            expect(harness.api.uploads, hasLength(1));
            expect(find.text('big.mov：文件太大'), findsOneWidget);
            expect(draft.text, '看看这张截图 @.tap-code/uploads/image-1a2b3c.png ');
          }
        } finally {
          await harness.close(tester);
        }
      });
    }
  }
}
