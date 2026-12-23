// 把檔案拖進會話畫面（對應網頁端 SessionView.tsx 的 onDragEnter…onDrop 與 styles.css 的 `.drop-hint`）：
// - 系統的拖放（Finder、iPhone 別的 App、瀏覽器）經平台通道 `tap-code/drop` 交過來：會話畫面眼前、能輸入時把收得下的範圍與
//   取消區交給原生那邊（`zones`）；經過時浮出「松开即可加到输入框」，在上方的取消區寫「松开即取消」；在加入的那一塊鬆手就上傳，
//   引用接在草稿後面（跟貼上同一條路），在取消區鬆手不加入。不能輸入時不收。
// - 對話裡的圖可以拖進會話（觸控長按、滑鼠按著拖），鬆手時讀原圖上傳。
// 截圖照手機與電腦、淺色與深色。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/drop_zone.dart';
import 'package:tap_code/pages/session/composer_pills.dart' show ComposerPill;
import 'package:tap_code/pages/session/drop_hint.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/platform/drop_files.dart';
import 'package:tap_code/platform/paste_files.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'golden_tones.dart';
import 'takeover_layout_test.dart' show TakeoverHarness;

const _channel = MethodChannel('tap-code/drop');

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
  late List<MethodCall> sent;
  setUpAll(() => HttpOverrides.global = null);
  setUp(() {
    DropFiles.reset();
    PasteFiles.reset();
    sent = [];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      sent.add(call);
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    DropFiles.reset();
    PasteFiles.reset();
  });

  /// 原生那邊送來的（over、leave、drop）。
  Future<void> native(WidgetTester tester, String method, [Object? arguments]) async {
    await messenger.handlePlatformMessage(
      'tap-code/drop',
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)),
      (_) {},
    );
    await tester.pump();
  }

  /// 最後一次交給原生那邊的範圍。
  DropZones? zones() => DropZones.fromMap(sent.lastWhere((call) => call.method == 'zones').arguments as Map?);

  /// 等上傳（假後端）與輸入卡更新。
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
  }

  for (final desktop in [false, true]) {
    for (final brightness in lightOnly) {
      final name = '${desktop ? 'desktop' : 'phone'}_${brightness.name}';
      testWidgets('系統拖進來的檔案：浮出提示，鬆手就上傳；取消區不收（${desktop ? '電腦' : '手機'}，${brightness.name}）', (tester) async {
        tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        if (!desktop) tester.view.padding = const FakeViewPadding(top: 59, bottom: 34);
        addTearDown(tester.view.reset);
        final png = (await tester.runAsync(_png))!;
        final harness = await TakeoverHarness.start(tester);
        try {
          // 電腦照實際的介面字號 14（整個畫面放大 14/13）。
          await tester.pumpWidget(harness.app(touch: !desktop, brightness: brightness, size: desktop ? 14 : 13));
          await harness.waitForControl(tester, true);
          await tester.pump();
          // 能輸入：會話畫面接手，把範圍交給原生那邊（整個會話畫面；取消區在上方，離邊 8、高 76，手機躲開狀態列）。
          expect(DropFiles.receiver, isNotNull);
          final area = zones()!;
          final view = tester.view.physicalSize / tester.view.devicePixelRatio;
          expect(area.target.left, closeTo(0, 0.01));
          expect(area.target.top, closeTo(0, 0.01));
          expect(area.target.right, closeTo(view.width, 0.01));
          expect(area.target.bottom, closeTo(view.height, 0.01));
          expect(area.cancel.height, closeTo(76, 0.01));
          expect(area.cancel.left, closeTo(8, 0.01));
          expect(area.cancel.right, closeTo(view.width - 8, 0.01));
          expect(area.cancel.top, closeTo(desktop ? 8 : 59, 0.01));

          final middle = Offset(view.width / 2, view.height * 0.6);
          await native(tester, 'over', {'x': middle.dx, 'y': middle.dy});
          expect(find.text('松开即可加到输入框'), findsOneWidget);
          expect(find.text('移到这里取消'), findsOneWidget);
          await tester.pump(const Duration(milliseconds: 200));
          // 畫出來的跟交給原生那邊的一樣；中間那一顆高 46（網頁端量到的：內距 12、圖示 22），字的行高照網頁端（手機 19.5、
          // 電腦 21）。
          Rect box(String text) =>
              tester.getRect(find.ancestor(of: find.text(text), matching: find.byType(Container)).first);
          final cancelBox = box('移到这里取消');
          expect(cancelBox.top, closeTo(area.cancel.top, 0.01));
          expect(cancelBox.left, closeTo(area.cancel.left, 0.01));
          expect(cancelBox.width, closeTo(area.cancel.width, 0.01));
          expect(cancelBox.height, closeTo(76, 0.01));
          expect(box('松开即可加到输入框').height, closeTo(46, 0.01));
          // 字的高照行高（Flutter 的文字排版把高進位到整數，多不到 1）。
          expect(tester.getRect(find.text('松开即可加到输入框')).height, closeTo(desktop ? 21 : 19.5, 1));
          await expectLater(find.byType(SessionScreen), matchesGoldenFile('goldens/drop_hint_$name.png'));

          // 移到取消區：寫「松开即取消」、變紅，在那裡鬆手不加入。
          final top = area.cancel.center;
          await native(tester, 'over', {'x': top.dx, 'y': top.dy});
          expect(find.text('松开即取消'), findsOneWidget);
          await tester.pump(const Duration(milliseconds: 200));
          if (!desktop) {
            await expectLater(find.byType(SessionScreen), matchesGoldenFile('goldens/drop_hint_cancel_$name.png'));
          }
          Map<String, Object?> dropped(Offset at) => {
            'x': at.dx,
            'y': at.dy,
            'text': '',
            'files': [
              {'name': 'screenshot.png', 'type': 'image/png', 'data': png},
            ],
          };
          await native(tester, 'leave');
          await native(tester, 'drop', dropped(top));
          await settle(tester);
          expect(harness.api.uploads, isEmpty);
          expect(find.text('松开即可加到输入框'), findsNothing);

          // 回到加入的那一塊鬆手：上傳，引用接在草稿後面，提示收起。
          await native(tester, 'over', {'x': middle.dx, 'y': middle.dy});
          expect(find.text('松开即可加到输入框'), findsOneWidget);
          await native(tester, 'leave');
          await native(tester, 'drop', dropped(middle));
          await settle(tester);
          expect(find.text('松开即可加到输入框'), findsNothing);
          expect(harness.api.uploads, hasLength(1));
          expect(harness.api.uploads.single.name, 'screenshot.png');
          expect(harness.api.uploads.single.type, 'image/png');
          expect(harness.composer(tester).controller.text, '@.tap-code/uploads/screenshot-1a2b3c.png ');
          expect(find.byType(ComposerPill), findsOneWidget);
          // 觸控裝置上不把焦點放進輸入卡（網頁端放好不動焦點，iPhone 上不跳出鍵盤）；電腦上輸入卡本來就有焦點。
          expect(tester.widget<EditableText>(harness.field).focusNode.hasFocus, desktop);

          if (!desktop && brightness == Brightness.light) {
            // 好幾個檔一起拖進來：一個一個上傳；太大的（原生那邊沒讀內容）照後端的回應寫「文件太大」。
            await native(tester, 'drop', {
              'x': middle.dx,
              'y': middle.dy,
              'files': [
                {'name': 'notes.md', 'type': 'text/markdown', 'data': Uint8List.fromList('# 笔记'.codeUnits)},
                {'name': 'big.mov', 'type': 'video/quicktime'},
              ],
            });
            await settle(tester);
            expect(harness.api.uploads.map((upload) => upload.name), ['screenshot.png', 'notes.md']);
            expect(find.text('big.mov：文件太大'), findsOneWidget);
            // 不在會話畫面上（視窗外）鬆手：不收。
            await native(tester, 'drop', dropped(Offset(view.width + 20, 10)));
            await settle(tester);
            expect(harness.api.uploads, hasLength(2));
          }
        } finally {
          await harness.close(tester);
        }
        // 會話畫面收掉了：告訴原生那邊不收。
        expect(DropFiles.receiver, isNull);
        expect(sent.last.method, 'zones');
        expect(sent.last.arguments, isNull);
      });
    }
  }

  testWidgets('不能輸入（輸入權在另一台）時不收，也不浮出提示', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final harness = await TakeoverHarness.start(tester, mine: false);
    try {
      await tester.pumpWidget(harness.app());
      await harness.waitForControl(tester, false);
      expect(DropFiles.receiver, isNull);
      expect(sent.where((call) => call.method == 'zones' && call.arguments != null), isEmpty);
      await native(tester, 'over', {'x': 195, 'y': 500});
      expect(find.text('松开即可加到输入框'), findsNothing);
    } finally {
      await harness.close(tester);
    }
  });

  group('對話裡的圖拖進會話', () {
    Widget app({required bool touch, required ValueChanged<List<DropUpload>> onFiles, bool enabled = true}) =>
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: const MediaQueryData(size: Size(390, 844)),
            child: UiScale(
              touch: touch,
              child: TapThemeScope(
                brightness: Brightness.light,
                child: Overlay(
                  initialEntries: [
                    OverlayEntry(
                      builder: (_) => SessionDrop(
                        enabled: enabled,
                        onFiles: onFiles,
                        child: Center(
                          child: Builder(
                            builder: (context) => dropDraggable(
                              context,
                              image: DraggedImage(
                                read: () async => Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 1, 2]),
                                path: '/srv/web-app/out/chart.svg',
                              ),
                              preview: const SizedBox(width: 60, height: 40),
                              child: Container(
                                key: const ValueKey('thumb'),
                                width: 60,
                                height: 40,
                                color: const Color(0xff7c8cff),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

    for (final touch in [true, false]) {
      testWidgets(touch ? '觸控：長按拖起來，鬆手讀原圖上傳；拖到取消區不收' : '滑鼠：按著拖進會話', (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final got = <DropUpload>[];
        await tester.pumpWidget(app(touch: touch, onFiles: got.addAll));
        final thumb = tester.getCenter(find.byKey(const ValueKey('thumb')));
        Future<TestGesture> lift() async {
          final gesture = await tester.startGesture(
            thumb,
            kind: touch ? PointerDeviceKind.touch : PointerDeviceKind.mouse,
          );
          if (touch) await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
          await gesture.moveBy(const Offset(0, -40));
          await tester.pump();
          return gesture;
        }

        // 拖到上方的取消區鬆手：不收。
        var gesture = await lift();
        expect(find.text('松开即可加到输入框'), findsOneWidget);
        // 取消區：頂端離 8、高 76（電腦上照 desktopPx 寫、整個畫面放大 14/13，在畫面上一樣）。
        await gesture.moveTo(const Offset(195, 38));
        await tester.pump();
        expect(find.text('松开即取消'), findsOneWidget);
        await gesture.up();
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        expect(got, isEmpty);
        expect(find.text('松开即取消'), findsNothing);

        // 拖到加入的那一塊鬆手：讀原圖，照內容與檔名取名。
        gesture = await lift();
        await gesture.moveTo(const Offset(195, 600));
        await tester.pump();
        expect(find.text('松开即可加到输入框'), findsOneWidget);
        await gesture.up();
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
        expect(find.text('松开即可加到输入框'), findsNothing);
        expect(got, hasLength(1));
        expect(got.single.name, 'chart.png');
        expect(got.single.type, 'image/png');
        expect((await tester.runAsync(got.single.read))!.length, 6);
      });
    }

    testWidgets('會話畫面不收時圖不能拖起來', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final got = <DropUpload>[];
      await tester.pumpWidget(app(touch: true, onFiles: got.addAll, enabled: false));
      final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('thumb'))));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await gesture.moveBy(const Offset(0, 200));
      await tester.pump();
      expect(find.text('松开即可加到输入框'), findsNothing);
      await gesture.up();
      await tester.pump();
      expect(got, isEmpty);
    });
  });
}
