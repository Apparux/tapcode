// 等你的卡片裡照回覆的樣子畫的 Markdown（提問前說明與 Markdown 詳情皆依對話格式渲染）：
// - 提問前的說明：CLI 經 MessageDisplay hook 交來的原文（提問的 `lead`）照對話裡畫回覆的那一套畫（網頁端 Conversation.tsx
//   的 AskLead：`.approval-lead-text.is-markdown` 裡的 Markdown，點檔案小膠囊打開預覽）；從終端讀的照舊是純文字。以前會話
//   畫面建 WaitingCard 時沒有傳 `markdown`，CLI 交來的原文也畫成純文字（`**`、`-`、``` 原樣露出）。
// - 計畫、子代理的指示（審批卡片的 `detailKind: markdown`，網頁端 ApprovalDetail 的 `.md.approval-md`）：照正文畫，不標
//   檔案小膠囊、不畫公式與圖表。以前畫成等寬的原文。
// 都經真的會話畫面接線（SessionScreen 建卡片），不是只把 `markdown` 交給 WaitingCard。截圖：手機 402×874、電腦 1280×860，
// 淺色與深色，1 倍。
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show TapGestureRecognizer;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/view_prefs.dart' show ViewPrefsData;
import 'package:tap_code/pages/session/approval.dart';
import 'package:tap_code/pages/session/files_panel.dart' show FilePreview;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart' show MarkdownView;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ViewPrefs;

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'reconnect_test.dart' show FakeApi;
import 'session_waiting_test.dart' show asking;

/// 提問前的說明：粗體、清單、行內程式碼（是路徑的畫成檔案小膠囊）、連結、表格、程式碼區塊。假的 Claude Code
/// （app/tool/preview/fake-claude.mjs 的 LEAD_SAMPLE）交出同一份，並排比對網頁端用；改了兩邊一起改。
const lead = '''先比较两种做法，再决定用哪个数据库：

- **SQLite**：单文件，改动集中在 `server/src/db.rs`
- **Postgres**：功能完整，需要另外部署，见[部署说明](https://example.com/deploy)

| 方案 | 迁移 |
| --- | --- |
| SQLite | 不需要 |
| Postgres | 需要 |

```sh
cargo test -p server
```''';

/// 計畫模式交出的計畫（ExitPlanMode）：後端的 detailKind 是 markdown。`$x$` 與 mermaid 在卡片上照原文（網頁端 live 是 false）。
const plan = '''## 修好登录

1. 在 `src/login.ts` 检查 **密码** 是否为空
2. 补上测试

```ts
if (!password) throw new Error('需要密码');
```''';

/// 一台伺服器，請求都送到假的後端。
class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

/// 對話紀錄：這一輪你的訊息（卡片接在它下面）。
Map<String, Object?> _page(String text) => {
  'parser': 1,
  'available': true,
  'agentSessionId': 'a1',
  'start': 0,
  'cursor': 100,
  'size': 100,
  'more': false,
  'events': [
    {'kind': 'user', 'uuid': 'u1', 'at': 1000, 'text': text},
  ],
};

FakeApi _fake(String prompt) =>
    FakeApi()..answer = (method, path) => method == 'GET' && path == '/sessions/s1/transcript' ? _page(prompt) : null;

/// CLI 在等你批准計畫（ExitPlanMode）。
Session planning() => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '修好登录',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'waiting', 'since': 5},
  'hooks': ['approvals', 'statusline', 'display'],
  'approval': {
    'id': 'x1',
    'tool': 'ExitPlanMode',
    'summary': '退出计划模式，按这个计划开始做',
    'detail': plan,
    'detailKind': 'markdown',
    'at': 5,
  },
});

/// 真的會話畫面：手機是觸控（402×874），電腦是滑鼠（1280×860），都是 1 倍；不畫像素小圖（截圖要固定）。
Widget _screen(Session session, FakeApi fake, {bool desktop = false, Brightness brightness = Brightness.light}) =>
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: !desktop,
        child: ViewPrefs(
          data: ViewPrefsData(
            uiSize: desktop ? 14 : 13,
            chatSize: desktop ? 15 : 14,
            enterSends: desktop,
            keybar: !desktop,
            mascots: false,
          ),
          child: TapThemeScope(
            brightness: brightness,
            child: DefaultTextStyle.merge(
              style: const TextStyle(fontFamily: testSans),
              child: child!,
            ),
          ),
        ),
      ),
      home: SessionScreen(
        session: session,
        space: _Space(fake),
        now: 10,
        waiting: 1,
        visible: false,
        onMenu: () {},
        onMissing: (_) {},
      ),
    );

void _size(WidgetTester tester, {required bool desktop}) {
  tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 卡片裡畫好的 Markdown。
Finder _cardMarkdown() => find.descendant(of: find.byType(WaitingCard), matching: find.byType(MarkdownView));

/// 卡片裡每一段字（RichText）的每一小段：字與它的樣式。
List<({String text, TextStyle? style, Object? recognizer})> _spans(WidgetTester tester, Finder within) => [
  for (final rich in tester.widgetList<RichText>(find.descendant(of: within, matching: find.byType(RichText))))
    ..._flatten(rich.text, null),
];

List<({String text, TextStyle? style, Object? recognizer})> _flatten(InlineSpan span, TextStyle? parent) {
  final out = <({String text, TextStyle? style, Object? recognizer})>[];
  if (span is! TextSpan) return out;
  final style = parent?.merge(span.style) ?? span.style;
  if ((span.text ?? '').isNotEmpty) out.add((text: span.text!, style: style, recognizer: span.recognizer));
  for (final child in span.children ?? const <InlineSpan>[]) {
    out.addAll(_flatten(child, style));
  }
  return out;
}

/// 清單的圓點（markdown.dart 的 _BulletPainter，跟瀏覽器的 disc 一樣畫出來）。
Finder _bullets(Finder within) => find.descendant(
  of: within,
  matching: find.byWidgetPredicate(
    (widget) => widget is CustomPaint && '${widget.painter.runtimeType}' == '_BulletPainter',
  ),
);

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
}

/// 收掉會話畫面，等它的計時器（重新連線、讀終端）走完。
Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 11));
}

void main() {
  testWidgets('CLI 交來的提問前說明照回覆的樣子畫：粗體、清單、行內程式碼、連結、表格、程式碼區塊，點路徑打開預覽', (tester) async {
    _size(tester, desktop: false);
    final fake = _fake('帮我选一个数据库');
    await tester.pumpWidget(_screen(asking(lead: lead), fake));
    await _settle(tester);
    expect(find.text('提问前的说明'), findsOneWidget);
    expect(find.text('回答后会出现在对话里'), findsOneWidget);
    // 說明超過 200 字預設收起，點擊標題列展開後再渲染 Markdown。
    expect(_cardMarkdown(), findsNothing);
    await tester.tap(find.text('提问前的说明'));
    await _settle(tester);
    final view = _cardMarkdown();
    expect(view, findsOneWidget);
    expect(tester.widget<MarkdownView>(view).text, lead);
    final spans = _spans(tester, view);
    final all = spans.map((span) => span.text).join();
    // 原文的記號都不露出。
    for (final mark in ['**', '```', '- ', '| ---', '[部署说明]']) {
      expect(all.contains(mark), isFalse, reason: '不該露出「$mark」');
    }
    // 粗體。
    final bold = spans.firstWhere((span) => span.text == 'SQLite');
    expect(bold.style?.fontWeight, FontWeight.w700);
    // 清單：兩個圓點，項目的字不帶「- 」。
    expect(_bullets(view), findsNWidgets(2));
    // 程式碼區塊與表格。
    final code = spans.firstWhere((span) => span.text.contains('cargo test -p server'));
    expect(code.style?.fontFamily, monoFamily);
    expect(find.descendant(of: view, matching: find.byType(Table)), findsOneWidget);
    expect(all, contains('不需要'));
    // 連結可以點，行內程式碼是路徑的畫成檔案小膠囊：點了推入預覽那一頁（手機）。
    expect(spans.firstWhere((span) => span.text == '部署说明').recognizer, isA<TapGestureRecognizer>());
    final file = spans.firstWhere((span) => span.text == 'server/src/db.rs');
    expect(file.style?.fontFamily, monoFamily);
    (file.recognizer! as TapGestureRecognizer).onTap!();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.widget<FilePreview>(find.byType(FilePreview)).path, 'server/src/db.rs');
    await _close(tester);
  });

  testWidgets('從終端讀的提問前說明照舊是純文字：Markdown 的記號原樣留著', (tester) async {
    _size(tester, desktop: false);
    final fake = _fake('帮我选一个数据库');
    await tester.pumpWidget(_screen(asking(), fake));
    final terminal = (tester.state(find.byType(SessionScreen)) as dynamic).terminal;
    terminal.write(
      Uint8List.fromList(
        utf8.encode('\x1b[H● 先看 **两种** 做法：`server/src/db.rs`\r\n──────────────────────\r\n 用哪个数据库？\r\n'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.text('读自终端，回答后会出现在对话里'), findsOneWidget);
    expect(find.text('先看 **两种** 做法：`server/src/db.rs`'), findsOneWidget);
    expect(_cardMarkdown(), findsNothing);
    await _close(tester);
  });

  testWidgets('計畫的審批卡片照正文畫：不標檔案小膠囊，字是卡片的字級', (tester) async {
    _size(tester, desktop: false);
    final fake = _fake('先做个计划');
    await tester.pumpWidget(_screen(planning(), fake));
    await _settle(tester);
    final view = _cardMarkdown();
    expect(view, findsOneWidget);
    final markdown = tester.widget<MarkdownView>(view);
    expect(markdown.text, plan);
    expect(markdown.onFile, isNull);
    // 計畫預覽開啟 live 模式以支援 Mermaid 與互動預覽。
    expect(markdown.live, isTrue);
    final spans = _spans(tester, view);
    expect(spans.map((span) => span.text).join().contains('**'), isFalse);
    expect(spans.firstWhere((span) => span.text == '密码').style?.fontWeight, FontWeight.w700);
    // 行內程式碼不是小膠囊（網頁端的 ApprovalDetail 不經 markFiles）。
    expect(spans.firstWhere((span) => span.text == 'src/login.ts').recognizer, isNull);
    // 正文是卡片的字（13×縮放，觸控 12.07）。
    expect(spans.firstWhere((span) => span.text.startsWith('补上测试')).style?.fontSize, closeTo(12.0714, 0.001));
    await _close(tester);
  });

  for (final desktop in [false, true]) {
    for (final brightness in lightOnly) {
      final name = '${desktop ? 'desktop' : 'phone'}_${brightness.name}';
      testWidgets('截圖：提問前的說明（${desktop ? '電腦' : '手機'}，${brightness.name}）', (tester) async {
        _size(tester, desktop: desktop);
        await tester.pumpWidget(
          _screen(
            asking(lead: lead),
            _fake('帮我选一个数据库'),
            desktop: desktop,
            brightness: brightness,
          ),
        );
        await _settle(tester);
        // 長說明預設收起，點擊標題列展開後再比對截圖。
        expect(find.text('提问前的说明'), findsOneWidget);
        expect(_cardMarkdown(), findsNothing);
        await tester.tap(find.text('提问前的说明'));
        await _settle(tester);
        expect(_cardMarkdown(), findsOneWidget);
        // 縮影與膠囊的位置在上一格畫完才更新：再走一格才是最後的樣子。
        await tester.pump();
        await expectLater(find.byType(SessionScreen), matchesGoldenFile('goldens/ask_lead_markdown_$name.png'));
        await _close(tester);
      });

      testWidgets('截圖：計畫的審批卡片（${desktop ? '電腦' : '手機'}，${brightness.name}）', (tester) async {
        _size(tester, desktop: desktop);
        await tester.pumpWidget(_screen(planning(), _fake('先做个计划'), desktop: desktop, brightness: brightness));
        await _settle(tester);
        expect(_cardMarkdown(), findsOneWidget);
        await expectLater(find.byType(SessionScreen), matchesGoldenFile('goldens/approval_plan_$name.png'));
        await _close(tester);
      });
    }
  }
}
