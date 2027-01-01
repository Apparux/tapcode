// 對話裡的圖（pages/session/chat_images.dart 接在 conversation.dart）：你的訊息附的圖在泡泡上面靠右、步驟底下工具
// 讀到的圖、做完收起的過程底下照樣顯示；縮圖大小跟網頁端量到的一樣（measure.mjs 的 images 情境，手機 402 寬）；
// 讀不到的不顯示；點了打開看圖（ui/image_viewer.dart）。回覆裡的 Markdown 圖片（MarkdownImage）：同一段裡並排
// （放不下時換行）、外距 4 6 4 0，讀不到時寫說明文字。測試圖跟假的 CLI 用同一份（tool/preview/png.mjs 產生）。
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_trace.dart' show TraceHead;
import 'package:tap_code/platform/photo_album.dart' show debugSaveImageOverride;
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;

Uint8List _fixture(String name) => File('test/fixtures/$name.png').readAsBytesSync();

/// 工具寫入的 SVG（透明底的柱狀圖，320×200；跟假的 CLI 的「画图」同一張）。
final _chart = Uint8List.fromList(
  utf8.encode(
    '<svg xmlns="http://www.w3.org/2000/svg" width="320" height="200" viewBox="0 0 320 200">'
    '${[
      for (final (i, h) in [80, 140, 110, 170, 60].indexed) '<rect x="${20 + i * 60}" y="${180 - h}" width="40" height="$h" rx="4" fill="#5b5bd6"/>',
    ].join()}'
    '<line x1="10" y1="180" x2="310" y2="180" stroke="#333" stroke-width="2"/></svg>',
  ),
);

class _Feed extends ChangeNotifier implements TranscriptSource {
  _Feed(List<TranscriptEvent> list, {this.broken = false}) : events = EventLog.of(list), timeline = buildTimeline(list);

  final bool broken;

  /// 要過的圖（看是不是照回覆的路徑要、原圖不帶寬高上限）。
  final asked = <String>[];

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => false;
  @override
  bool get older => false;
  @override
  final EventLog events;
  @override
  final Timeline timeline;
  @override
  List<Subagent> get subagents => const [];
  @override
  Future<void> loadOlder() async {}

  /// 你的訊息附一般與很長的圖；工具 t1、t2、t3 讀到一般、很扁、很長的圖。
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) async {
    asked.add(ref.path('s', thumb: thumb));
    if (broken) throw StateError('读不到');
    if (ref.file != null) return ref.vector ? _chart : _fixture('normal');
    if (ref.src != null) {
      if (ref.src == 'missing.png') throw StateError('没有这个文件');
      if (ref.src == 'tall.png') return _fixture('tall');
      return _fixture(ref.src == 'banner.png' ? 'wide' : 'normal');
    }
    final name = switch ((ref.tool, ref.index)) {
      (null, 0) || ('t1', _) => 'normal',
      ('t2', _) => 'wide',
      _ => 'tall',
    };
    return _fixture(name);
  }
}

List<TranscriptEvent> _events({bool done = false}) => [
  UserEvent(uuid: 'u1', at: 1000, text: '看图', images: 2),
  for (final (index, name) in ['screenshot.png', 'banner.png', 'long-page.png'].indexed) ...[
    ToolEvent(uuid: 'a$index', at: 1100, id: 't${index + 1}', name: 'Read', summary: name),
    ResultEvent(uuid: 'r$index', at: 1200, id: 't${index + 1}', ok: true, images: 1),
  ],
  AssistantEvent(uuid: 'b1', at: 1300, text: '看了三张图。', model: 'claude-opus-5-5'),
  if (done) TurnEvent(at: 1400, ms: 2100),
];

Widget _view(TranscriptSource feed, List<String> missing) => Builder(
  builder: (context) => ColoredBox(
    color: TapTheme.colorsOf(context).bg,
    child: Conversation(
      feed: feed,
      agent: 'claude',
      live: false,
      running: false,
      onMissing: missing.add,
      reply: (text, image) => MarkdownView(text, image: image),
    ),
  ),
);

/// 用 Write 寫一張 SVG、一張 PNG，SVG 再改一次（假的 CLI 的「画图」）。
List<TranscriptEvent> _drawings() => [
  UserEvent(uuid: 'u1', at: 1000, text: '画图'),
  for (final (index, name) in ['chart.svg', 'photo.png', 'chart.svg'].indexed) ...[
    ToolEvent(uuid: 'w$index', at: 1100, cwd: '/p', id: 'w${index + 1}', name: 'Write', summary: name),
    ResultEvent(uuid: 'x$index', at: 1200, id: 'w${index + 1}', ok: true),
  ],
  AssistantEvent(uuid: 'b1', at: 1300, text: '画好了。', model: 'claude-opus-5-5'),
];

/// 回覆用 Markdown 引用專案裡的兩張圖（一般、很扁）與一張不存在的圖（假的 CLI 的「配图」）。
List<TranscriptEvent> _pictures() => [
  UserEvent(uuid: 'u1', at: 1000, text: '配图'),
  AssistantEvent(
    uuid: 'b1',
    at: 1300,
    text: '配了两张图：\n\n![截图](shot.png) ![横幅](banner.png)\n\n找不到的图：![流程图](missing.png)',
    model: 'claude-opus-5-5',
  ),
];

/// 讓圖真的讀進來、解碼完（測試的時間是假的，讀檔與解碼要在真的時間裡跑）：等到 [images] 張圖的元件都出來，
/// 再多給解碼的時間。整套測試一起跑時機器忙，固定等一下不夠，照實際出來的張數等。
Future<void> _settle(WidgetTester tester, {int images = 5}) async {
  for (var i = 0; i < 60 && find.byType(Image).evaluate().length < images; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await tester.pump();
  }
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await tester.pump();
  }
}

/// 畫面上的縮圖（外框，含 1 的邊），照畫面上的位置排（一排一排由上而下，同一排的縮圖上下置中、中線一樣，再由左而右；對話清單是反過來排的，語意的順序不是畫面的順序）。
List<Rect> _thumbs(WidgetTester tester) =>
    [for (final element in find.bySemanticsLabel('查看图片').evaluate()) tester.getRect(find.byWidget(element.widget))]
      ..sort(
        (a, b) =>
            a.center.dy.round() != b.center.dy.round() ? a.center.dy.compareTo(b.center.dy) : a.left.compareTo(b.left),
      );

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('對話裡的圖（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(_view(_Feed(_events()), []), brightness));
      await _settle(tester);
      await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/chat_images_${brightness.name}.png'));
    });
  }

  testWidgets('大小跟網頁端量到的一樣：一般的照比例、很扁的寬 78vw、很長的最窄 56；你的訊息附的圖靠右', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_view(_Feed(_events()), []), Brightness.light));
    await _settle(tester);
    final thumbs = _thumbs(tester);
    expect(thumbs.length, 5);
    String size(Rect rect) => '${rect.width.toStringAsFixed(1)}×${rect.height.toStringAsFixed(1)}';
    // 你的訊息：一般、很長；步驟：一般、很扁（手機上第三張要往右滑才看得到，照樣在排裡）、很長。
    expect(thumbs.map(size), ['249.6×141.3', '58.0×141.3', '249.6×141.3', '315.6×80.4', '58.0×141.3']);
    // 靠右：你的訊息那一排的最後一張跟泡泡同一條右緣（對話區右邊的留白 22，泡泡往外多出 12）。
    expect(thumbs[1].right, closeTo(402 - 22 + 12, 0.5));
    // 附圖不受「最寬 84%」限制：兩張並排時都完整露出，右邊那一張不會被切掉。
    final strips = [
      for (final scroll in find.byType(SingleChildScrollView).evaluate()) tester.getRect(find.byWidget(scroll.widget)),
    ];
    expect(
      strips.where((strip) => strip.left <= thumbs[0].left + 0.5 && strip.right >= thumbs[1].right - 0.5),
      isNotEmpty,
      reason: '縮圖 ${thumbs.take(2)}，各排 $strips',
    );
    // 步驟那一排從正文的左緣開始。
    expect(thumbs[2].left, closeTo(22, 0.5));
  });

  testWidgets('讀不到的圖不顯示；點了打開看圖', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_view(_Feed(_events(), broken: true), []), Brightness.light));
    await _settle(tester, images: 0);
    expect(find.bySemanticsLabel('查看图片'), findsNothing);
    final missing = <String>[];
    await tester.pumpWidget(wrap(_view(_Feed(_events()), missing), Brightness.light));
    await _settle(tester);
    await tester.tap(find.bySemanticsLabel('查看图片').first);
    await _settle(tester, images: 6);
    expect(find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == '关闭'), findsOneWidget);
    expect(missing, isEmpty);
  });

  for (final brightness in Brightness.values) {
    testWidgets('回覆裡的 Markdown 圖片（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(_view(_Feed(_pictures()), []), brightness));
      await _settle(tester, images: 2);
      await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/markdown_images_${brightness.name}.png'));
    });
  }

  testWidgets('回覆裡的圖：照回覆的路徑要縮圖，放不下時換行，讀不到的寫說明文字；點了看原圖', (tester) async {
    await phone(tester);
    final feed = _Feed(_pictures());
    await tester.pumpWidget(wrap(_view(feed, []), Brightness.light));
    await _settle(tester, images: 2);
    expect(feed.asked, [
      '/sessions/s/transcript/image?uuid=b1&src=shot.png&w=1280&h=480',
      '/sessions/s/transcript/image?uuid=b1&src=banner.png&w=1280&h=480',
      '/sessions/s/transcript/image?uuid=b1&src=missing.png&w=1280&h=480',
    ]);
    final shot = tester.getRect(find.bySemanticsLabel('查看图片：截图'));
    final banner = tester.getRect(find.bySemanticsLabel('查看图片：横幅'));
    String size(Rect rect) => '${rect.width.toStringAsFixed(1)}×${rect.height.toStringAsFixed(1)}';
    // 跟對話裡其他縮圖一樣大（網頁端量到 249.6×141.3、315.5×80.4）；同段相鄰兩張在手機 402 寬放不下時換到下一排，
    // 排與排沿用對話縮圖列間距 6，第二張的上緣在第一張下面 141.3 + 6 = 147.3。
    expect([size(shot), size(banner)], ['249.6×141.3', '315.6×80.4']);
    expect([shot.left, banner.left], [22, 22]);
    expect(banner.top - shot.top, closeTo(147.3, 0.5));
    expect(find.text('流程图'), findsOneWidget);
    feed.asked.clear();
    await tester.tap(find.bySemanticsLabel('查看图片：截图'));
    await _settle(tester, images: 3);
    expect(feed.asked, ['/sessions/s/transcript/image?uuid=b1&src=shot.png']);
    expect(find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == '截图'), findsWidgets);
  });

  testWidgets('回覆裡同段放得下的多張圖片（含連結圖片）：並排在同一排、上緣對齊、水平隔 6，且不與文字同一行', (tester) async {
    await phone(tester);
    final openedLinks = <String>[];
    final events = <TranscriptEvent>[
      UserEvent(uuid: 'u1', at: 1000, text: '并排配图'),
      AssistantEvent(
        uuid: 'b1',
        at: 1300,
        text: '两张缩图并排：\n![长截图](tall.png) [![普通截图](shot.png)](https://example.com/shot)',
        model: 'claude-opus-5-5',
      ),
    ];
    final feed = _Feed(events);
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => ColoredBox(
            color: TapTheme.colorsOf(context).bg,
            child: Conversation(
              feed: feed,
              agent: 'claude',
              live: false,
              running: false,
              onMissing: (_) {},
              reply: (text, image) => MarkdownView(text, image: image, onLink: openedLinks.add),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await _settle(tester, images: 2);

    final tall = tester.getRect(find.bySemanticsLabel('查看图片：长截图'));
    final shot = tester.getRect(find.bySemanticsLabel('普通截图'));
    expect(tall.left, closeTo(22, 0.5));
    expect(shot.top, closeTo(tall.top, 0.5), reason: '同段兩張縮圖並排且上緣對齊');
    expect(shot.left - tall.right, closeTo(6.0, 0.5), reason: '沿用對話縮圖列水平間距 6');

    await tester.tap(find.bySemanticsLabel('普通截图'));
    await tester.pump();
    expect(openedLinks, ['https://example.com/shot']);
  });

  testWidgets('表格格子裡的圖：留在格內、寬度不超出畫面，不因量測欄寬而出錯', (tester) async {
    await phone(tester);
    final feed = _Feed([
      UserEvent(uuid: 'u1', at: 1000, text: '表格配图'),
      AssistantEvent(
        uuid: 'b1',
        at: 1300,
        text: '| 名称 | 截图 | 链接 |\n| --- | --- | --- |\n| 首页的说明文字 | ![截图](shot.png) | [![横幅](banner.png)](https://example.com) |',
        model: 'claude-opus-5-5',
      ),
    ]);
    await tester.pumpWidget(wrap(_view(feed, []), Brightness.light));
    await _settle(tester, images: 2);
    expect(tester.takeException(), isNull);
    final shot = tester.getRect(find.bySemanticsLabel('查看图片：截图'));
    expect(shot.width, greaterThan(20));
    expect(shot.right, lessThan(402));
  });

  // 核對「找不到的图：」與讀不到圖片小框 `[流程图]` 的縱向位置（402×874）：文字與圖片分行，相鄰區塊之間均保持段落間距 9.8（0.7em），
  // 讀不到的小框左緣對齊正文（22）、高 24.6。
  testWidgets('回覆裡讀不到的圖：與文字分行、左緣對齊正文、與上段文字隔段落間距 9.8，小框高 24.6', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_view(_Feed(_pictures()), []), Brightness.light));
    await _settle(tester, images: 2);
    RenderParagraph paragraph(bool Function(String text) match) => tester.renderObject<RenderParagraph>(
      find.byWidgetPredicate((widget) => widget is RichText && match(widget.text.toPlainText())),
    );
    // 段落的框（外面那一層補了行高取整的差額，跟網頁端一樣高）。
    Rect block(RenderParagraph text) =>
        (text.parent! as RenderBox).localToGlobal(Offset.zero) & (text.parent! as RenderBox).size;
    Rect glyphs(RenderParagraph text) => text
        .getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 5))
        .first
        .toRect()
        .shift(text.localToGlobal(Offset.zero));
    final first = paragraph((text) => text.startsWith('配了两张图'));
    final banner = tester.getRect(find.bySemanticsLabel('查看图片：横幅'));
    final missing = paragraph((text) => text.startsWith('找不到的图'));
    expect(block(missing).top - banner.bottom, closeTo(9.8, 0.5));
    expect(block(missing).height, closeTo(22.4, 0.5));
    final pill = tester.getRect(find.ancestor(of: find.text('流程图'), matching: find.byType(CustomPaint)).first);
    expect(pill.left, closeTo(22, 0.5));
    expect(pill.top - block(missing).bottom, closeTo(9.8, 0.5));
    // 小框裡的字一行 18.57，App 的行高取整數是 19：25.0。
    expect(pill.height, closeTo(24.6, 0.5));
    // 字在那一行裡的位置跟一般的段落一樣。
    expect(glyphs(missing).top - block(missing).top, closeTo(glyphs(first).top - block(first).top, 0.5));
  });

  for (final brightness in Brightness.values) {
    testWidgets('工具寫入的圖片檔（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(_view(_Feed(_drawings()), []), brightness));
      await _settle(tester, images: 1);
      await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/written_images_${brightness.name}.png'));
    });
  }

  testWidgets('工具寫入的圖片檔：同一個檔只留最後一次、寫上檔名；向量圖高度一律 150u、點了看原圖', (tester) async {
    await phone(tester);
    final feed = _Feed(_drawings());
    await tester.pumpWidget(wrap(_view(feed, []), Brightness.light));
    await _settle(tester, images: 1);
    final photo = tester.getRect(find.bySemanticsLabel('查看图片：photo.png'));
    final chart = tester.getRect(find.bySemanticsLabel('查看图片：chart.svg'));
    String size(Rect rect) => '${rect.width.toStringAsFixed(1)}×${rect.height.toStringAsFixed(1)}';
    // 網頁端量到（measure.mjs 的 drawings 情境，手機 402 寬）：249.6×141.3、224.8×141.3，PNG 在前（SVG 最後又改一次）。
    expect([size(photo), size(chart)], ['249.6×141.3', '224.9×141.3']);
    expect(chart.left, closeTo(photo.right + 6, 0.1));
    expect(find.bySemanticsLabel('查看图片：chart.svg'), findsOneWidget);
    feed.asked.clear();
    // 右邊那一張超出畫面（橫向捲動）：點看得到的左邊。
    await tester.tapAt(chart.centerLeft + const Offset(30, 0));
    await _settle(tester, images: 1);
    expect(
      find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == 'chart.svg'),
      findsWidgets,
    );
  });

  testWidgets('做完收起的過程：裡面工具讀到的圖照樣顯示在步驟那一行下面', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_view(_Feed(_events(done: true)), []), Brightness.light));
    await _settle(tester);
    expect(tester.widget<TraceHead>(find.byType(TraceHead)).open, isFalse);
    expect(_thumbs(tester).length, 5);
  });

  testWidgets('電腦：縮圖的框 1、圓角 10 是 CSS 像素（乘 desktopPx，放大之後剛好）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      wrap(UiScale(touch: false, child: _view(_Feed(_events(done: true)), [])), Brightness.light),
    );
    await _settle(tester);
    final thumb = find.bySemanticsLabel('查看图片').first;
    final box = tester.widget<Container>(find.descendant(of: thumb, matching: find.byType(Container)).first);
    final decoration = box.decoration! as BoxDecoration;
    expect(decoration.border!.top.width, closeTo(desktopPx, 0.001));
    expect((decoration.borderRadius! as BorderRadius).topLeft.x, closeTo(TapSizes.radiusMd * desktopPx, 0.001));
  });

  // 核對縮圖列的縱向位置：步驟那一行 28 高（上下外距 −5），縮圖列上下內距 2 4，下面隔 10 接回答。
  testWidgets('做完收起的過程：步驟那一行下面隔 5 接縮圖列，縮圖列下面隔 10 接回答', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_view(_Feed(_events(done: true)), []), Brightness.light));
    await _settle(tester);
    final fold = tester.getRect(find.bySemanticsLabel(RegExp('^步骤：')));
    expect(fold.height, closeTo(28, 0.05));
    final strip = [
      for (final thumb in _thumbs(tester))
        if (thumb.top > fold.bottom) thumb,
    ];
    expect(strip, hasLength(3));
    final top = strip.map((thumb) => thumb.top).reduce(math.min);
    final bottom = strip.map((thumb) => thumb.bottom).reduce(math.max);
    // 隔 5，加上縮圖列的上內距 2。
    expect(top - fold.bottom, closeTo(7, 0.01));
    // 縮圖列的下內距 4，再隔 10。
    final answer = tester.getRect(find.textContaining('看了三张图', findRichText: true).first);
    expect(answer.top - bottom, closeTo(14, 0.01));
  });

  testWidgets('全對話統一圖片畫廊：點擊回覆內 Markdown 圖片可左右滑動串聯使用者附圖與回覆配圖，並一鍵保存當前圖片', (tester) async {
    await phone(tester);
    final savedFiles = <String>[];
    debugSaveImageOverride = (bytes, {required fileName}) async {
      savedFiles.add(fileName);
    };
    addTearDown(() => debugSaveImageOverride = null);

    final mixed = _Feed([
      UserEvent(uuid: 'u1', at: 1000, text: '附上原图', images: 1),
      AssistantEvent(
        uuid: 'b1',
        at: 1300,
        text: '配了两张图：\n\n![截图](shot.png) ![横幅](banner.png)',
        model: 'claude-opus-5-5',
      ),
    ]);
    await tester.pumpWidget(wrap(_view(mixed, []), Brightness.light));
    await _settle(tester, images: 3);

    // 點擊第 2 張（Markdown 的「截图」）：在全對話 3 張畫廊中應位於 2 / 3。
    await tester.tap(find.bySemanticsLabel('查看图片：截图'));
    await _settle(tester, images: 4);
    expect(find.text('2 / 3'), findsOneWidget);
    expect(find.text('· 截图'), findsOneWidget);

    // 往左滑到第 3 張（「横幅」banner.png），點擊保存應存為 banner.png。
    await tester.timedDragFrom(const Offset(200, 437), const Offset(-260, 0), const Duration(milliseconds: 240));
    await _settle(tester, images: 4);
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.text('3 / 3'), findsOneWidget);
    expect(find.text('· 横幅'), findsOneWidget);

    await tester.tap(find.text('保存到相册'));
    await tester.pump();
    expect(savedFiles, ['banner.png']);
    await tester.pump(const Duration(milliseconds: 2000));
  });
}
