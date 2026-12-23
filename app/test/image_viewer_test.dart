// 看圖（ui/image_viewer.dart，網頁端 web/src/ImageViewer.tsx）：載入中轉圈、整張放得下、右上角關閉鍵（離邊 12、
// 40 見方）、剛打開的提示（2.6 秒後收起）、雙擊放大兩倍並寫倍數（點了回到整張）、上下滑過 110 關閉（不到就彈回）、
// 讀不到時寫「图片无法显示」、Esc 關閉。大小照網頁端量到的（measure.mjs 的 images 情境加 OPEN_IMAGE）。
import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/controls.dart' show Spinner;
import 'package:tap_code/ui/image_viewer.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;

Uint8List _normal() => File('test/fixtures/normal.png').readAsBytesSync();

/// 一頁上面一顆「打开」鍵：按了看圖，[load] 讀原圖。
Widget _host(Future<Uint8List> Function() load) => Builder(
  builder: (context) => Center(
    child: GestureDetector(
      onTap: () => showImageViewer(context, load: load),
      child: const SizedBox(width: 120, height: 40, child: Text('打开')),
    ),
  ),
);

/// 讀圖與解碼要在真的時間裡跑。
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 往前推 [ms] 毫秒，一幀一幀推（動畫要好幾幀才跑完；一次 pump 一段長時間只畫一幀）。
Future<void> _frames(WidgetTester tester, int ms) async {
  for (var i = 0; i < ms ~/ 20; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// 有名稱的那一顆（語意的名稱）：看圖頁的語意樹在測試裡查不到，照元件找。
Finder _named(String label) =>
    find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == label);

bool _open() => _named('关闭').evaluate().isNotEmpty;

void main() {
  testWidgets('載入中轉圈，出來後整張放得下；關閉鍵在右上角；提示 2.6 秒後收起', (tester) async {
    await phone(tester);
    final loading = Completer<Uint8List>();
    await tester.pumpWidget(wrap(_host(() => loading.future), Brightness.light));
    await tester.tap(find.text('打开'));
    // 剛推進來的那一幀頁面還在台下（轉場計算用），多推幾幀。
    await _frames(tester, 200);
    expect(find.byType(Spinner), findsOneWidget);
    loading.complete(_normal());
    await _settle(tester);
    expect(find.byType(Spinner), findsNothing);
    // 640×360 的圖在 402 寬的手機上（不到 600 寬不留邊）：寬撐滿，高照比例，上下置中。
    final image = tester.getRect(find.byType(Image));
    expect(image.width, 402);
    expect(image.height, closeTo(226.1, 0.1));
    expect(image.center.dy, closeTo(437, 0.1));
    final close = tester.getRect(_named('关闭'));
    expect(close, const Rect.fromLTWH(350, 12, 40, 40));
    expect(find.text('双指缩放 · 双击放大'), findsOneWidget);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/image_viewer.png'));
    await tester.pump(const Duration(milliseconds: 2700));
    expect(find.text('双指缩放 · 双击放大'), findsNothing);
  });

  testWidgets('雙擊放大兩倍、寫倍數；點倍數回到整張', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_host(() async => _normal()), Brightness.light));
    await tester.tap(find.text('打开'));
    await _settle(tester);
    final center = tester.getCenter(find.byType(Image));
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(center);
    await _frames(tester, 400);
    expect(find.text('200%'), findsOneWidget);
    expect(find.text('双指缩放 · 双击放大'), findsNothing);
    await tester.tap(_named('已放大到 200%，回到整张'));
    await _frames(tester, 400);
    expect(find.text('200%'), findsNothing);
  });

  testWidgets('沒放大時上下滑：不到 110 彈回，滑過 110 關閉', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_host(() async => _normal()), Brightness.light));
    await tester.tap(find.text('打开'));
    await _settle(tester);
    await tester.timedDragFrom(const Offset(200, 400), const Offset(0, 60), const Duration(milliseconds: 600));
    await _frames(tester, 400);
    expect(_open(), isTrue);
    await tester.timedDragFrom(const Offset(200, 400), const Offset(0, 180), const Duration(milliseconds: 600));
    await _frames(tester, 400);
    expect(_open(), isFalse);
  });

  testWidgets('讀不到時寫「图片无法显示」；Esc、關閉鍵都能關', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_host(() async => throw StateError('读不到')), Brightness.light));
    await tester.tap(find.text('打开'));
    await _settle(tester);
    expect(find.text('图片无法显示'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _frames(tester, 400);
    expect(_open(), isFalse);
    await tester.tap(find.text('打开'));
    await _settle(tester);
    await tester.tap(_named('关闭'));
    await _frames(tester, 400);
    expect(_open(), isFalse);
  });

  testWidgets('寬的畫面：小圖不放大（照原圖大小，置中）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrap(_host(() async => _normal()), Brightness.light));
    await tester.tap(find.text('打开'));
    await _settle(tester);
    final image = tester.getRect(find.byType(Image));
    expect(image, Rect.fromCenter(center: const Offset(640, 430), width: 640, height: 360));
  });

  testWidgets('多圖畫廊：手機單指橫滑順暢切頁，頂欄同步顯示標題，保存與複製使用當前滑到的項目', (tester) async {
    await phone(tester);
    final saved = <(int, String, String)>[];
    final copied = <(int, String, String)>[];
    final entries = [
      ImageViewerEntry(load: () async => _normal(), label: '首张架构图', fileName: 'first.png'),
      ImageViewerEntry(load: () async => _normal(), label: '次张流程图', fileName: 'second.png'),
    ];
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => Center(
            child: GestureDetector(
              onTap: () => showImageViewer(
                context,
                gallery: entries,
                saveLabel: '保存到相册',
                savedLabel: '已保存到相册',
                onSaveEntry: (bytes, entry) async =>
                    saved.add((bytes.length, entry.label, entry.suggestedFileName)),
                onCopyEntry: (bytes, entry) async =>
                    copied.add((bytes.length, entry.label, entry.suggestedFileName)),
              ),
              child: const SizedBox(width: 120, height: 40, child: Text('打开画廊')),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.text('打开画廊'));
    await _settle(tester);

    expect(find.text('1 / 2'), findsOneWidget);
    expect(find.text('· 首张架构图'), findsOneWidget);
    expect(_named('第 1 张，共 2 张'), findsOneWidget);
    expect(find.text('保存到相册'), findsOneWidget);

    // 直接在圖片中心以單指往左橫滑切頁（驗證 InteractiveViewer 不搶單指橫滑手勢）。
    final center = tester.getCenter(find.byType(Image).first);
    await tester.timedDragFrom(center, const Offset(-260, 0), const Duration(milliseconds: 240));
    await _settle(tester);
    await _frames(tester, 300);

    expect(find.text('2 / 2'), findsOneWidget);
    expect(find.text('· 次张流程图'), findsOneWidget);
    expect(_named('第 2 张，共 2 张'), findsOneWidget);

    await tester.tap(_named('保存到相册'));
    await tester.pump();
    expect(find.text('已保存到相册'), findsOneWidget);
    expect(saved, [(_normal().length, '次张流程图', 'second.png')]);

    await tester.tap(_named('复制图片'));
    await tester.pump();
    expect(copied, [(_normal().length, '次张流程图', 'second.png')]);
    // 推完 1.8 秒狀態復位計時器，避免殘留 pending timer。
    await tester.pump(const Duration(milliseconds: 2000));
  });
}
