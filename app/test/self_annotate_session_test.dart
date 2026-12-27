// 「标注这个画面…」接到工作區與會話畫面（pages/workspace.dart 的 _selfAnnotate、session/session_screen.dart 的 _putFeedback，
// 網頁端 App.tsx 的 SelfAnnotate 與 SessionView.tsx 的 putFeedback）：手機從頂欄「⋯」、電腦從搜尋面板的「标注这个画面」打開；
// 按「完成」時截圖上傳到這個會話，那段話放進它的輸入卡（草稿是空的換成這段話，有字時接在後面另起一行），電腦上接著聚焦
// 輸入框，觸控不聚焦；按「取消」草稿不動；會話結束了照實說。截圖換成假的（debugSelfShot；真的截圖見 self_annotate_test）。
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/preview_feedback.dart' show ComposerFeedback;
import 'package:tap_code/pages/palette.dart';
import 'package:tap_code/pages/self_annotate.dart';
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/image_markup.dart';
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/state/away_store.dart';
import 'package:tap_code/state/draft_store.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/session_handles.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/app_shot.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';

/// 記下上傳的假後端（其他請求照 PagesApi：沒登記的回 404）。
class _Api extends PagesApi {
  _Api() : super({});

  final uploads = <({String session, String name, int size, String? type})>[];

  @override
  Future<String> upload(String session, String name, List<int> bytes, {String? type}) async {
    uploads.add((session: session, name: name, size: bytes.length, type: type));
    return '.tap-code/uploads/preview-1a2b3c.png';
  }
}

/// 一張 40×30 的假截圖。
Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 40, 30), Paint()..color = const Color(0xff7c8cff));
  final image = await recorder.endRecording().toImage(40, 30);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

Future<({_Api api, DraftStore drafts})> _open(
  WidgetTester tester, {
  required bool touch,
  String draft = '',
  String status = 'running',
}) async {
  tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final png = (await tester.runAsync(_png))!;
  debugSelfShot = (_) async => AppShotImage(png: png, width: touch ? 402 : 1280, height: touch ? 874 : 860);
  final api = _Api();
  final workspace = PagesWorkspace(
    api,
    sessions: [
      pagesSession('s1', {'status': status}),
    ],
  );
  final drafts = DraftStore.memory({if (draft.isNotEmpty) 's1': draft});
  final prefs = Prefs.memory({'swipeHinted': true, 'lastSession': 's1'}, AwayStore.memory(), drafts);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => AppShot(
        child: UiScale(
          touch: touch,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
      ),
      home: WorkspacePage(workspace: workspace, prefs: prefs),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  return (api: api, drafts: drafts);
}

Future<void> _finish(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  // 會話串流連線的逾時（10 秒）走完。
  await tester.pump(const Duration(seconds: 11));
}

/// 等真的非同步工作（解碼、編碼）與計時走完，直到 [until] 成立。
Future<void> _settle(WidgetTester tester, bool Function() until) async {
  for (var round = 0; round < 200 && !until(); round++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump(const Duration(milliseconds: 30));
  }
  expect(until(), isTrue);
}

bool _markupOpen() => find.byType(ImageMarkup).evaluate().isNotEmpty;

/// 手機：頂欄「⋯」的「标注这个画面…」；電腦：會話欄的「搜索」打開搜尋面板，點「标注这个画面」。
Future<void> _start(WidgetTester tester, {required bool touch}) async {
  if (touch) {
    await tester.tap(find.bySemanticsLabel('更多操作').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('标注这个画面…'));
  } else {
    // 電腦版會話欄的「搜索」（只有圖示與快捷鍵；手機是頂上的「搜索会话」）；「标注这个画面」隨打隨出。
    await tester.tap(find.bySemanticsLabel('搜索').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.descendant(of: find.byType(Palette), matching: find.byType(EditableText)), '标注');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final item = find.descendant(of: find.byType(Palette), matching: find.text('标注这个画面'));
    expect(item, findsOneWidget);
    expect(find.text('截取 Tap-Code 的画面，在图上标注后放进输入框'), findsOneWidget);
    await tester.tap(item);
  }
  await tester.pump();
  await _settle(tester, () => find.bySemanticsLabel('图片').evaluate().isNotEmpty);
  await tester.pump(const Duration(milliseconds: 300));
}

const _text =
    '界面反馈：见下面标出的地方\n'
    '画面：Tap-Code /s/s1，浅色（视口 402×874，手机尺寸）\n'
    '截图：@.tap-code/uploads/preview-1a2b3c.png';

bool _composerFocused(WidgetTester tester) =>
    tester.widget<Composer>(find.byType(Composer, skipOffstage: false)).focusNode.hasPrimaryFocus;

void main() {
  setUp(SessionHandles.reset);
  tearDown(() => debugSelfShot = null);

  testWidgets('手機：「⋯」的「标注这个画面…」→「完成」：截圖上傳到這個會話，那段話換掉空的草稿；觸控不聚焦', (tester) async {
    final (:api, :drafts) = await _open(tester, touch: true);
    await _start(tester, touch: true);
    await tester.tap(find.bySemanticsLabel('完成'));
    await _settle(tester, () => api.uploads.isNotEmpty && !_markupOpen());
    expect(api.uploads.single.session, 's1');
    expect((api.uploads.single.name, api.uploads.single.type), ('preview.png', 'image/png'));
    await tester.pump();
    expect(drafts.text('s1'), _text);
    expect(_composerFocused(tester), isFalse);
    await _finish(tester);
  });

  testWidgets('電腦：搜尋面板的「标注这个画面」→「完成」：接在原本的草稿後面另起一行，輸入框接著有焦點', (tester) async {
    final (:api, :drafts) = await _open(tester, touch: false, draft: '先看这里');
    await _start(tester, touch: false);
    await tester.tap(find.bySemanticsLabel('完成'));
    await _settle(tester, () => api.uploads.isNotEmpty && !_markupOpen());
    await tester.pump();
    await tester.pump();
    expect(
      drafts.text('s1'),
      '先看这里 \n'
      '界面反馈：见下面标出的地方\n'
      '画面：Tap-Code /s/s1，浅色（视口 1280×860）\n'
      '截图：@.tap-code/uploads/preview-1a2b3c.png ',
    );
    expect(_composerFocused(tester), isTrue);
    await _finish(tester);
  });

  testWidgets('按「取消」：不上傳，草稿不動', (tester) async {
    final (:api, :drafts) = await _open(tester, touch: true, draft: '先看这里');
    await _start(tester, touch: true);
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(_markupOpen(), isFalse);
    expect(api.uploads, isEmpty);
    expect(drafts.text('s1'), '先看这里');
    await _finish(tester);
  });

  testWidgets('會話已結束：頂欄「⋯」與搜尋面板都沒有這一項；直接交給會話畫面時照實說，不上傳', (tester) async {
    final (:api, drafts: _) = await _open(tester, touch: true, status: 'exited');
    await tester.tap(find.bySemanticsLabel('更多操作').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('标注这个画面…'), findsNothing);
    final put = SessionHandles.feedback('s1', ComposerFeedback(image: Uint8List(4), compose: (_) => ''));
    expect(put, isNotNull);
    await expectLater(
      put!,
      throwsA(isA<MarkupRefused>().having((error) => error.message, 'message', '会话已经结束，没有输入框可以放')),
    );
    expect(api.uploads, isEmpty);
    await _finish(tester);
  });

  testWidgets('沒有截圖也照樣放進輸入卡；會話畫面收掉時拿掉放進輸入卡的登記', (tester) async {
    final (:api, :drafts) = await _open(tester, touch: true);
    await SessionHandles.feedback('s1', ComposerFeedback(compose: (image) => '界面反馈：间距太大（$image）'));
    expect(drafts.text('s1'), '界面反馈：间距太大（null）');
    expect(api.uploads, isEmpty);
    await _finish(tester);
    expect(SessionHandles.feedback('s1', ComposerFeedback(compose: (_) => '')), isNull);
  });
}
