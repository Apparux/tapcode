// 對話裡展開「编辑」那一步看這次的改動（對應網頁端 Conversation.tsx 的 ToolRow 與 StepDetail）：
// - 改動檔案的那一步（編輯、寫入）可以展開：網頁端的 expandable 算 `result.diff`，以前 App 只算結果的字、命令與參數，
//   沒有字的「编辑」點了展不開。
// - 展開後畫這次的改動（跟右側欄「改动」同一個 DiffView，上下排列；行號是刪掉的行用舊檔的、其他用新檔的，不能選字），
//   最後一顆「预览文件」（`.text-button.step-open`，往左挪 8），點擊後跟那一列的「预览」一樣打開那個檔。讀檔那一步展開後
//   最後也有它；沒有預覽（StepFiles 沒給）時不放。
// - 對話內搜尋到改動裡的字：那一步自己展開、標示符合處，算進「第幾處」。
// 測試資料：讀 src/login.ts、把「需要密码」改成
// 「请输入密码」。截圖：手機 402×874、電腦 1280×860（對話區在會話欄右邊，同 turn_footer_test 的 deskChat），1 倍。
import 'package:clock/clock.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey, TextInputAction;
import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/view_prefs.dart' show chatColumn;
import 'package:tap_code/pages/session/chat_search.dart' show ChatSearchBar;
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/diff_view.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart' show FindText;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ChatColumn;

import 'conversation_test.dart' show Fixed;
import 'login_test.dart' show wrap;

const _before =
    'export function login(name: string, password: string) {\n  if (!password) throw new Error("需要密码");\n  return name.trim();\n}\n';

/// 截圖的時刻固定在這一天中午（收尾列今天只寫時:分）；那一輪 10:57 開始（本地時間，跟時區無關）。
final _today = DateTime(2026, 11, 14, 12);
final _start = DateTime(2026, 11, 14, 10, 57).millisecondsSinceEpoch;

/// 一輪：讀 src/login.ts、改掉報錯的字，回覆、一輪結束（7.8 秒）。
List<TranscriptEvent> editRound({List<String>? lines}) => [
  UserEvent(uuid: 'u1', at: _start + 1000, text: '把登录的报错改得清楚一点'),
  ThinkingEvent(uuid: 'k1', at: _start + 1500, text: '先看 login.ts 现在怎么写。'),
  ToolEvent(uuid: 't1', at: _start + 3000, cwd: '/work/web-app', id: 'read', name: 'Read', summary: 'src/login.ts'),
  ResultEvent(
    uuid: 'r1',
    at: _start + 4500,
    id: 'read',
    ok: true,
    text: [for (final (index, line) in _before.split('\n').indexed) '${'${index + 1}'.padLeft(6)}\t$line'].join('\n'),
  ),
  ToolEvent(uuid: 't2', at: _start + 6000, cwd: '/work/web-app', id: 'edit', name: 'Edit', summary: 'src/login.ts'),
  ResultEvent(
    uuid: 'r2',
    at: _start + 7500,
    id: 'edit',
    ok: true,
    diff: [
      Hunk(
        oldStart: 1,
        oldLines: 4,
        newStart: 1,
        newLines: 4,
        lines:
            lines ??
            [
              ' export function login(name: string, password: string) {',
              '-  if (!password) throw new Error("需要密码");',
              '+  if (!password) throw new Error("请输入密码");',
              '   return name.trim();',
              ' }',
            ],
      ),
    ],
    added: 1,
    removed: 1,
  ),
  AssistantEvent(uuid: 'a1', at: _start + 8000, text: '改好了：缺少密码时提示「请输入密码」。', model: 'claude-opus-5-5'),
  TurnEvent(at: _start + 8800, ms: 7800),
];

/// 對話（有預覽時包著 StepFiles，像會話畫面一樣）；[desktop] 時照 turn_footer_test 的 deskChat 放在會話欄右邊。
Widget _chat(
  List<TranscriptEvent> events, {
  bool desktop = false,
  void Function(String path, String? uuid, String? cwd)? onPreview,
}) => Builder(
  builder: (context) {
    final conversation = StepFiles(
      onPreview: onPreview,
      child: Conversation(feed: Fixed(events), agent: 'claude', live: false, onMissing: (_) {}),
    );
    if (!desktop) return ColoredBox(color: TapTheme.colorsOf(context).bg, child: conversation);
    return UiScale(
      touch: false,
      child: ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: Padding(
          padding: EdgeInsets.fromLTRB(272 * desktopPx, 46 * desktopPx, 0, 172.8 * desktopPx),
          child: ChatColumn(
            width: chatColumn(1008 * desktopPx, 'full', px: desktopPx),
            child: conversation,
          ),
        ),
      ),
    );
  },
);

void _size(WidgetTester tester, {required bool desktop}) {
  tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Finder _label(Pattern text) => find.bySemanticsLabel(text);

/// 照名稱點最後一個（對話裡最下面的那一個）。
Future<void> _tapLast(WidgetTester tester, Pattern label) async {
  final found = _label(label);
  expect(found, findsWidgets, reason: '找不到「$label」');
  await tester.ensureVisible(found.last);
  await tester.pumpAndSettle();
  await tester.tap(found.last);
  await tester.pumpAndSettle();
}

/// 展開做完的過程、步驟，再展開「编辑」那一步。
Future<void> _openEdit(WidgetTester tester) async {
  await _tapLast(tester, RegExp('工作了'));
  if (_label(RegExp(r'^编辑')).evaluate().isEmpty) await _tapLast(tester, RegExp('个步骤'));
  await _tapLast(tester, RegExp(r'^编辑'));
}

void main() {
  testWidgets('「编辑」那一步可以展開：畫這次的改動（行號：刪掉的用舊檔的），最後「预览文件」打開那個檔', (tester) async {
    _size(tester, desktop: false);
    final opened = <(String, String?, String?)>[];
    await tester.pumpWidget(
      wrap(_chat(editRound(), onPreview: (path, uuid, cwd) => opened.add((path, uuid, cwd))), Brightness.light),
    );
    await tester.pumpAndSettle();
    await _tapLast(tester, RegExp('工作了'));
    if (_label(RegExp(r'^编辑')).evaluate().isEmpty) await _tapLast(tester, RegExp('个步骤'));
    final row = tester.getSemantics(_label(RegExp(r'^编辑')).last);
    expect(row.flagsCollection.isEnabled.toString(), endsWith('isTrue'), reason: '「编辑」那一列按得下（以前是停用的）');
    expect(row.flagsCollection.isExpanded.toString(), endsWith('isFalse'));
    expect(find.byType(DiffView), findsNothing);
    await _tapLast(tester, RegExp(r'^编辑'));
    expect(tester.getSemantics(_label(RegExp(r'^编辑')).last).flagsCollection.isExpanded.toString(), endsWith('isTrue'));
    final diff = find.byType(DiffView);
    expect(diff, findsOneWidget);
    // 行號：沒變的、新增的用新檔的，刪掉的用舊檔的（網頁端 diff.ts 的 hunkRows）。
    final numbers = [
      for (final element in find.descendant(of: diff, matching: find.byType(Text)).evaluate())
        if (RegExp(r'^\d+$').hasMatch((element.widget as Text).data ?? '')) (element.widget as Text).data,
    ];
    expect(numbers, ['1', '2', '2', '3', '4']);
    expect(
      find.descendant(of: diff, matching: find.text('  if (!password) throw new Error("请输入密码");')),
      findsOneWidget,
    );
    // 手機端省略詳情底部的重複「预览文件」按鈕，保留步驟列上的單一預覽入口（路徑、紀錄那一行的 uuid 與當時的工作目錄）。
    expect(_label('预览文件'), findsNothing);
    final open = _label('预览 src/login.ts').last;
    await tester.tap(open);
    await tester.pump();
    expect(opened, [('src/login.ts', 't2', '/work/web-app')]);
    // 收起。
    await _tapLast(tester, RegExp(r'^编辑'));
    expect(find.byType(DiffView), findsNothing);
  });

  testWidgets('桌面端讀檔那一步展開後保留「预览文件」，手機端去重；沒有預覽（StepFiles 沒給）時都不放', (tester) async {
    _size(tester, desktop: true);
    final opened = <(String, String?, String?)>[];
    await tester.pumpWidget(
      wrap(
        _chat(editRound(), desktop: true, onPreview: (path, uuid, cwd) => opened.add((path, uuid, cwd))),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await _tapLast(tester, RegExp('工作了'));
    if (_label(RegExp(r'^读取')).evaluate().isEmpty) await _tapLast(tester, RegExp('个步骤'));
    await _tapLast(tester, RegExp(r'^读取'));
    expect(_label('预览文件'), findsOneWidget);
    await tester.tap(_label('预览文件'));
    await tester.pump();
    expect(opened, [('src/login.ts', 't1', '/work/web-app')]);

    _size(tester, desktop: false);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(wrap(_chat(editRound()), Brightness.light));
    await tester.pumpAndSettle();
    await _openEdit(tester);
    expect(find.byType(DiffView), findsOneWidget);
    expect(_label('预览文件'), findsNothing);
    expect(_label('预览 src/login.ts'), findsNothing);
  });

  testWidgets('改動的行號不能選字（`.diff-num` 的 user-select: none），程式碼可以', (tester) async {
    _size(tester, desktop: false);
    await tester.pumpWidget(wrap(_chat(editRound(), onPreview: (_, _, _) {}), Brightness.light));
    await tester.pumpAndSettle();
    await _openEdit(tester);
    final diff = find.byType(DiffView);
    final number = find.descendant(of: diff, matching: find.text('3'));
    expect(
      find.ancestor(of: number, matching: find.byWidgetPredicate((widget) => widget is SelectionContainer)),
      findsWidgets,
    );
    RenderParagraph paragraph(Finder text) =>
        tester.renderObject<RenderParagraph>(find.descendant(of: text, matching: find.byType(RichText)).first);
    final code = find.descendant(of: diff, matching: find.text('  return name.trim();'));
    expect(paragraph(code).registrar, isNotNull, reason: '程式碼登記在對話的選取區裡');
    expect(paragraph(number).registrar, isNull, reason: '行號不登記');
  });

  testWidgets('對話內搜尋到改動裡的字：那一步自己展開、標示，算進「第幾處」', (tester) async {
    _size(tester, desktop: false);
    final lines = [' const a = 1;', '-const marker = "旧";', '+const marker = "UNIQUE_DIFF_WORD";', ' export {};'];
    await tester.pumpWidget(wrap(_chat(editRound(lines: lines), onPreview: (_, _, _) {}), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.byType(DiffView), findsNothing);
    // 照 chat_search_test 的 _search：有名稱的那一顆（Semantics 元件的名稱）。
    Finder named(String label) =>
        find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == label);
    await tester.tap(named('搜索对话').first);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(CupertinoTextField), 'unique_diff_word');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.byType(DiffView), findsOneWidget);
    expect(
      [for (final element in find.byType(FindText).evaluate()) (element.widget as FindText).text],
      ['const marker = "UNIQUE_DIFF_WORD";'],
    );
    expect(find.descendant(of: find.byType(ChatSearchBar), matching: find.text('1 / 1')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(DiffView), findsNothing);
  });

  for (final desktop in [false, true]) {
    for (final brightness in Brightness.values) {
      final name = '${desktop ? 'desktop' : 'phone'}_${brightness.name}';
      testWidgets('截圖：展開的「编辑」那一步（$name）', (tester) async {
        _size(tester, desktop: desktop);
        await withClock(Clock.fixed(_today), () async {
          await tester.pumpWidget(wrap(_chat(editRound(), desktop: desktop, onPreview: (_, _, _) {}), brightness));
          await tester.pumpAndSettle();
          await _openEdit(tester);
          await tester.ensureVisible(desktop ? _label('预览文件') : find.byType(DiffView));
          await tester.pumpAndSettle();
        });
        await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/edit_step_$name.png'));
      });
    }
  }
}
