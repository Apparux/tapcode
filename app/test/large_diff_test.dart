// 右側欄「改动」的大型改動（超過 DiffView.virtualizeThreshold 列，只建看得到的那幾列）要跟小型改動（全部建出來）的結果一致：
// - 寫到一半的評論捲出畫面再捲回來還在；
// - 選取後複製的內容完整、行與行之間有換行，不含行號與增刪記號；
// - 點托盤裡的評論捲得到那張卡片，之後不再移動畫面。
// 每一項都用 60 行與 400 行各跑一次，預期的內容相同：60 行走小型改動的畫法，等於拿它的結果當標準。
import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/gestures.dart' show PointerScrollEvent, kDoubleTapMinTime, kLongPressTimeout;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey, SystemChannels;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart'
    show MaterialApp, SelectableRegionState, SelectionArea, SelectionAreaState, ThemeData;
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/pages/session/changes_panel.dart';
import 'package:tap_code/pages/session/diff_notes.dart';
import 'package:tap_code/state/diff_notes.dart';
import 'package:tap_code/state/git_feed.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';

const _path = 'src/big.ts';
const _other = 'src/other.ts';

/// 一份改動：[rows] 帶著增刪記號；[heads] 是第幾行開始新的一段。
class _Diff {
  _Diff(this.rows, {this.heads = const [0]});

  /// [n] 行新增：每 7 行有一行很長（折成好幾行），每 11 行有一個空行。
  factory _Diff.added(int n, {List<int> heads = const [0], String name = 'value'}) =>
      _Diff([for (var i = 1; i <= n; i++) '+${_code(i, name)}'], heads: heads);

  /// [n] 行裡刪除、新增與沒變的輪流出現：左右對照時刪除與新增配成一列，每 10 行少 2 列，兩種排法的高度一定不同。
  factory _Diff.mixed(int n) => _Diff([
    for (var i = 1; i <= n; i++)
      switch (i % 10) {
        1 || 2 || 3 || 4 || 5 => '-const value$i = $i;',
        6 || 7 => '+const value$i = $i;',
        _ => ' const value$i = $i;',
      },
  ]);

  final List<String> rows;
  final List<int> heads;

  static String _code(int i, String name) => i % 11 == 0
      ? ''
      : i % 7 == 0
      ? '  const $name$i = compute($i, "${'long argument text ' * (3 + i % 5 * 4)}");'
      : 'const $name$i = $i;';

  /// 第 [line] 行（從 1 起）的內容。
  String code(int line) => rows[line - 1].substring(1);

  /// 複製出來的第 [from] 到 [to] 行：不含行號與記號，空行是一個空白（畫面上那一行就是一個空白）。
  List<String> copied(int from, int to) => [for (var i = from; i <= to; i++) code(i).isEmpty ? ' ' : code(i)];

  String get text {
    final out = StringBuffer();
    var oldAt = 1;
    for (final (at, head) in heads.indexed) {
      final end = at + 1 < heads.length ? heads[at + 1] : rows.length;
      final part = rows.sublist(head, end);
      final before = part.where((row) => !row.startsWith('+')).length;
      final after = part.where((row) => !row.startsWith('-')).length;
      out.writeln('@@ -${before == 0 ? oldAt - 1 : oldAt},$before +${head + 1},$after @@');
      part.forEach(out.writeln);
      oldAt += before;
    }
    return '$out';
  }
}

/// 打開的面板：照 [open] 顯示，跟真的外層一樣接 onOpen。
class _Panel {
  _Panel(this.session, this.prefs);

  final String session;
  final Prefs? prefs;
  late StateSetter _set;
  String? open;

  DiffNotes get notes => DiffNotes.of(prefs, session);

  void rebuild() => _set(() {});
  void show(String? path) => _set(() => open = path);

  String note(int line, _Diff diff, String text, {String path = _path, String? code, String? by}) {
    notes.put((id: null, path: path, line: line, removed: false, code: code ?? diff.code(line), note: text, by: by));
    return notes.list.firstWhere((comment) => comment.note == text).id;
  }
}

var _sessions = 0;

/// 打開 [diffs] 的面板。[touch]：手機（402×874）；不然是電腦，右側欄寬 [width]。
Future<_Panel> _open(
  WidgetTester tester,
  Map<String, _Diff> diffs, {
  required bool touch,
  String? open = _path,
  double width = 460,
  bool? split,
  void Function(_Panel panel)? before,
}) async {
  tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final prefs = split == null ? null : (Prefs.memory()..diffSplit = split);
  final panel = _Panel('large${_sessions++}', prefs)..open = open;
  before?.call(panel);
  final status = {
    'repo': true,
    'branch': 'main',
    'ahead': 0,
    'behind': 0,
    'files': [
      for (final MapEntry(:key, :value) in diffs.entries)
        {'path': key, 'kind': 'modified', 'added': value.rows.length, 'removed': 0, 'binary': false},
    ],
    'truncated': false,
  };
  final api = PagesApi({
    'GET /sessions/${panel.session}/git': (_, _) => status,
    'GET /sessions/${panel.session}/git/diff': (uri, _) => {
      'text': diffs[uri.queryParameters['path']]!.text,
      'truncated': false,
    },
  });
  final space = PagesSpace(api);
  final feed = GitFeed(space, panel.session)..settle(status.cast<String, dynamic>());
  addTearDown(feed.dispose);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => UiScale(
        touch: touch,
        child: TapThemeScope(brightness: Brightness.light, child: child!),
      ),
      home: Align(
        alignment: Alignment.topRight,
        child: SizedBox(
          width: touch ? null : width,
          child: StatefulBuilder(
            builder: (context, set) {
              panel._set = set;
              return ChangesPanel(
                space: space,
                session: panel.session,
                agent: 'claude',
                timeline: null,
                timelineLoading: false,
                git: feed,
                scope: ChangeScope.git,
                open: panel.open,
                sheet: touch,
                working: false,
                compose: 0,
                prefs: prefs,
                onScope: (_) {},
                onOpen: panel.show,
                onPreview: (_) {},
                onMissing: (_) {},
              );
            },
          ),
        ),
      ),
    ),
  );
  await _loaded(tester);
  // 折不折行記在整個程式裡，前一項測試沒有切回來時先切回來。
  await _wrap(tester, true);
  return panel;
}

/// 切換自動折行與橫向捲動，只排一格就停：畫出來的第一格就要是對的，不能先閃到別處。
Future<void> _wrap(WidgetTester tester, bool on) async {
  final button = find.bySemanticsLabel(on ? '切换为自动折行' : '切换为横向滚动');
  if (button.evaluate().isEmpty) return;
  await tester.tap(button);
  await tester.pump();
}

/// 切換左右對照與上下排列，只排一格就停。
Future<void> _split(WidgetTester tester) async {
  await tester.tap(find.bySemanticsLabel('左右对照'));
  await tester.pump();
}

Rect _view(WidgetTester tester) => tester.getRect(find.byWidget(_scrollable(tester)));

/// 半行程式碼多高：露出不到半行的不算看得到。
const _half = 11.1429 * 1.5 / 2;

/// 畫面最上面看得到的那一行程式碼，以及它的頂端離捲動區頂端多遠（被切掉一部分時是負的）。跟捲動距離同一個單位：電腦版整個
/// 畫面另外放大過。
({String code, double top}) _topRow(WidgetTester tester, _Diff diff) {
  final codes = {for (var i = 1; i <= diff.rows.length; i++) diff.code(i)}..remove('');
  final view = _view(tester);
  final scale = view.height / _scroll(tester).viewportDimension;
  final rows = [
    for (final element in find.byType(RichText).evaluate())
      if (element.renderObject case final RenderParagraph paragraph)
        if (paragraph.text.toPlainText() case final text when codes.contains(text))
          if (paragraph.localToGlobal(Offset.zero) & paragraph.size case final rect
              when rect.bottom > view.top + _half * scale)
            (code: text, top: (rect.top - view.top) / scale),
  ]..sort((a, b) => a.top.compareTo(b.top));
  return rows.first;
}

/// [code] 那一行的頂端離捲動區頂端多遠，單位同 [_topRow]。
double _topOf(WidgetTester tester, String code) {
  final view = _view(tester);
  return (tester.getTopLeft(find.text(code)).dy - view.top) * _scroll(tester).viewportDimension / view.height;
}

/// 等 diff 讀到（假的接口也經過非同步的 JSON），畫面停下來。
Future<void> _loaded(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
  await _frames(tester, 6);
}

Future<void> _frames(WidgetTester tester, int count) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 5));
}

/// diff 的捲動位置（面板裡最長的那一個）。
ScrollPosition _scroll(WidgetTester tester) => tester
    .stateList<ScrollableState>(find.byType(Scrollable))
    .map((state) => state.position)
    .where((position) => position.axis == Axis.vertical)
    .reduce((a, b) => a.maxScrollExtent >= b.maxScrollExtent ? a : b);

/// 一步一步捲到 [to]（使用者捲動時中間的每一段都會建出來）。
Future<void> _scrollTo(WidgetTester tester, double to) async {
  final position = _scroll(tester);
  while ((position.pixels - to).abs() > 1) {
    final before = position.pixels;
    position.jumpTo((before + (to - before).clamp(-600.0, 600.0)).clamp(0.0, position.maxScrollExtent));
    await tester.pump(const Duration(milliseconds: 16));
    if (position.pixels == before) break;
  }
  await tester.pump(const Duration(milliseconds: 100));
}

Future<void> _toEnd(WidgetTester tester) => _scrollTo(tester, double.maxFinite);

/// 建出來的程式碼列數（含畫面外保留著的）。
int _mounted() => find.textContaining('const value', skipOffstage: false).evaluate().length;

/// 那一行程式碼裡第 [offset] 個字的位置。
Offset _at(WidgetTester tester, String code, int offset) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find.descendant(of: find.text(code), matching: find.byType(RichText)).first,
  );
  final caret = paragraph.getOffsetForCaret(TextPosition(offset: offset), Rect.zero);
  return paragraph.localToGlobal(caret + Offset(0, paragraph.getFullHeightForCaret(TextPosition(offset: offset)) / 2));
}

SelectableRegionState _region(WidgetTester tester) =>
    tester.state<SelectionAreaState>(find.byType(SelectionArea).last).selectableRegion;

/// 複製現在的選取，傳回放進剪貼簿的內容。
Future<String?> _copy(WidgetTester tester) async {
  String? copied;
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
  // 走快捷鍵同一個動作（區域的 copySelection 會順便清除選取）。
  Actions.invoke(
    tester.element(find.descendant(of: find.byType(SelectionArea).last, matching: find.byType(RichText)).first),
    CopySelectionTextIntent.copy,
  );
  await tester.pump(const Duration(milliseconds: 50));
  return copied;
}

/// 用滑鼠從 [from] 拖到 [to]。
Future<void> _drag(WidgetTester tester, Offset from, Offset to) async {
  final mouse = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
  await tester.pump(const Duration(milliseconds: 20));
  await mouse.moveTo(Offset.lerp(from, to, 0.5)!);
  await tester.pump(const Duration(milliseconds: 20));
  await mouse.moveTo(to);
  await tester.pump(const Duration(milliseconds: 20));
  await mouse.up();
  await tester.pump(const Duration(milliseconds: 100));
}

/// 在 [from] 連點兩下選一個詞，按住拖到 [to]，傳回放開後複製的內容。
Future<String?> _dragWords(WidgetTester tester, Offset from, Offset to) async {
  final mouse = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
  await mouse.up();
  await tester.pump(kDoubleTapMinTime);
  await mouse.down(from);
  await tester.pump(const Duration(milliseconds: 20));
  for (final share in [0.5, 1.0]) {
    await mouse.moveTo(Offset.lerp(from, to, share)!);
    await tester.pump(const Duration(milliseconds: 20));
  }
  await mouse.up();
  await tester.pump(const Duration(milliseconds: 400));
  return _copy(tester);
}

/// 畫面上標示成選取的字（照螢幕由上到下）；建出來但在畫面外的也算。
List<String> _painted(WidgetTester tester) => [
  for (final element in find.byType(RichText, skipOffstage: false).evaluate())
    if (element.renderObject case final RenderParagraph paragraph)
      for (final selection in paragraph.selections)
        if (!selection.isCollapsed) selection.textInside(paragraph.text.toPlainText()),
];

Finder get _editor => find.byType(NoteEditor);
Finder get _field => find.descendant(of: _editor, matching: find.byType(EditableText));

String _draft(WidgetTester tester) => tester.widget<EditableText>(_field).controller.text;

/// 點第 [line] 行寫評論。
Future<void> _write(WidgetTester tester, int line, String text) async {
  await tester.tap(find.bySemanticsLabel('评论这一行 $line').first);
  await _frames(tester, 3);
  await tester.enterText(_field, text);
  await tester.pump();
}

Future<void> _blur(WidgetTester tester) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await _frames(tester, 2);
}

/// 打開托盤，點寫著 [text] 的那一條。
Future<void> _pick(WidgetTester tester, String text, {bool settle = true}) async {
  await tester.tap(find.textContaining('条评论').last);
  await _frames(tester, 3);
  await tester.tap(find.descendant(of: find.byType(NotesTray), matching: find.textContaining(text)).first);
  if (settle) await _frames(tester, 10);
}

/// 看得到寫著 [text] 的評論（整張卡片在捲動區裡）。
void _expectSeen(WidgetTester tester, Finder card) {
  expect(card, findsOneWidget);
  final view = _view(tester);
  final rect = tester.getRect(card);
  expect(rect.top, greaterThanOrEqualTo(view.top - 0.5));
  expect(rect.bottom, lessThanOrEqualTo(view.bottom + 0.5));
}

Scrollable _scrollable(WidgetTester tester) =>
    tester.widgetList<Scrollable>(find.byType(Scrollable)).firstWhere((widget) {
      final position = _scroll(tester);
      return widget.controller?.positions.contains(position) ?? false;
    });

Finder _card(String text) => find.ancestor(of: find.text(text), matching: find.byType(NoteCard));

void main() {
  for (final n in [60, 400]) {
    for (final touch in [true, false]) {
      final where = '$n 行，${touch ? '手机' : '电脑'}';

      group('評論草稿（$where）', () {
        testWidgets('寫到一半失焦，捲出畫面再捲回來還在，也不搶焦點', (tester) async {
          await _open(tester, {_path: _Diff.added(n)}, touch: touch);
          await _write(tester, 3, '寫到一半的評論');
          await _blur(tester);
          await _toEnd(tester);
          await _scrollTo(tester, 0);
          expect(_draft(tester), '寫到一半的評論');
          expect(tester.widget<EditableText>(_field).focusNode.hasFocus, isFalse);
          expect(_scroll(tester).pixels, 0);
          // 捲回來之後接著寫，再捲走一次。
          await tester.enterText(_field, '寫到一半的評論，再補一句');
          await _blur(tester);
          await _toEnd(tester);
          await _scrollTo(tester, 0);
          expect(_draft(tester), '寫到一半的評論，再補一句');
          await _close(tester);
        });

        testWidgets('修改既有的評論，捲走再捲回來是改到一半的內容', (tester) async {
          final diff = _Diff.added(n);
          await _open(tester, {_path: diff}, touch: touch, before: (panel) => panel.note(4, diff, '原本的評論'));
          await tester.tap(find.bySemanticsLabel('编辑评论'));
          await _frames(tester, 3);
          expect(_draft(tester), '原本的評論');
          await tester.enterText(_field, '改到一半');
          await _blur(tester);
          await _toEnd(tester);
          await _scrollTo(tester, 0);
          expect(_draft(tester), '改到一半');
          await _close(tester);
        });

        testWidgets('打字不重建面板，游標留在原處', (tester) async {
          final panel = await _open(tester, {_path: _Diff.added(n)}, touch: touch);
          await _write(tester, 3, '前後');
          final field = tester.state<EditableTextState>(_field);
          var built = 0;
          debugOnRebuildDirtyWidget = (element, _) {
            if (element.widget is ChangesPanel) built++;
          };
          tester.testTextInput.updateEditingValue(
            const TextEditingValue(text: '前中後', selection: TextSelection.collapsed(offset: 2)),
          );
          await _frames(tester, 2);
          debugOnRebuildDirtyWidget = null;
          expect(built, 0);
          panel.rebuild();
          await _frames(tester, 2);
          expect(tester.state<EditableTextState>(_field), same(field));
          expect(field.textEditingValue.text, '前中後');
          expect(field.textEditingValue.selection, const TextSelection.collapsed(offset: 2));
          await _close(tester);
        });

        testWidgets('兩個檔案各自的草稿：同一行也不會混在一起', (tester) async {
          final panel = await _open(tester, {
            _path: _Diff.added(n),
            _other: _Diff.added(n, name: 'other'),
          }, touch: touch);
          await _write(tester, 3, '第一個檔案的草稿');
          await _blur(tester);
          panel.show(_other);
          await _loaded(tester);
          expect(_editor, findsNothing);
          await _write(tester, 3, '第二個檔案的草稿');
          await _blur(tester);
          panel.show(_path);
          await _loaded(tester);
          expect(_draft(tester), '第一個檔案的草稿');
          await _toEnd(tester);
          await _scrollTo(tester, 0);
          expect(_draft(tester), '第一個檔案的草稿');
          panel.show(_other);
          await _loaded(tester);
          expect(_draft(tester), '第二個檔案的草稿');
          await _close(tester);
        });
      });

      group('評論跳轉（$where）', () {
        testWidgets('目標在下方：捲到看得見那張卡片，之後重建不再移動', (tester) async {
          final diff = _Diff.added(n);
          final panel = await _open(
            tester,
            {_path: diff},
            touch: touch,
            before: (panel) => panel.note(n - 12, diff, '下方的目標'),
          );
          expect(_scroll(tester).pixels, 0);
          await _pick(tester, '下方的目標');
          _expectSeen(tester, _card('下方的目標'));
          await _scrollTo(tester, 0);
          for (var i = 0; i < 4; i++) {
            panel.rebuild();
            await _frames(tester, 2);
          }
          expect(_scroll(tester).pixels, 0);
          await _close(tester);
        });

        testWidgets('目標在上方：捲回去看得見那張卡片', (tester) async {
          final diff = _Diff.added(n);
          await _open(tester, {_path: diff}, touch: touch, before: (panel) => panel.note(n ~/ 3, diff, '上方的目標'));
          await _toEnd(tester);
          final end = _scroll(tester).pixels;
          await _pick(tester, '上方的目標');
          _expectSeen(tester, _card('上方的目標'));
          expect(_scroll(tester).pixels, lessThan(end));
          await _close(tester);
        });

        testWidgets('檔案尚未開啟：開啟後捲到那張卡片', (tester) async {
          final diff = _Diff.added(n);
          final panel = await _open(
            tester,
            {_path: diff, _other: _Diff.added(n, name: 'other')},
            touch: touch,
            open: null,
            before: (panel) => panel.note(n - 12, diff, '還沒開的檔案'),
          );
          await _pick(tester, '還沒開的檔案');
          await _loaded(tester);
          await _frames(tester, 6);
          expect(panel.open, _path);
          _expectSeen(tester, _card('還沒開的檔案'));
          // 開著另一個檔案時也一樣。
          panel.show(_other);
          await _loaded(tester);
          expect(_scroll(tester).pixels, 0);
          await _pick(tester, '還沒開的檔案');
          await _loaded(tester);
          await _frames(tester, 6);
          _expectSeen(tester, _card('還沒開的檔案'));
          await _close(tester);
        });

        testWidgets('對不上原本那一行的評論、正在修改的評論也捲得到', (tester) async {
          final diff = _Diff.added(n);
          final panel = await _open(
            tester,
            {_path: diff},
            touch: touch,
            before: (panel) {
              panel.note(5, diff, '那一行已經變了', code: '這個檔案裡沒有的一行');
              panel.note(n - 20, diff, '正在修改的');
            },
          );
          await _pick(tester, '那一行已經變了');
          _expectSeen(tester, _card('那一行已經變了'));
          await _pick(tester, '正在修改的');
          _expectSeen(tester, _card('正在修改的'));
          await tester.tap(find.descendant(of: _card('正在修改的'), matching: find.bySemanticsLabel('编辑评论')));
          await _frames(tester, 3);
          await _blur(tester);
          await _scrollTo(tester, 0);
          await _pick(tester, '正在修改的');
          _expectSeen(tester, _editor);
          expect(panel.notes.list, hasLength(2));
          await _close(tester);
        });

        testWidgets('捲動途中使用者自己捲動、或評論已刪除：就此結束，不再移動畫面', (tester) async {
          final diff = _Diff.added(n);
          late String id;
          final panel = await _open(
            tester,
            {_path: diff},
            touch: touch,
            before: (panel) => id = panel.note(n - 12, diff, '中途放棄的目標'),
          );
          await _pick(tester, '中途放棄的目標', settle: false);
          await tester.pump(const Duration(milliseconds: 16));
          final view = tester.getCenter(find.byType(ChangesPanel));
          final down = _scroll(tester).pixels < 60;
          await tester.sendEventToBinding(PointerScrollEvent(position: view, scrollDelta: Offset(0, down ? 60 : -60)));
          await _frames(tester, 3);
          final stopped = _scroll(tester).pixels;
          for (var i = 0; i < 3; i++) {
            panel.rebuild();
            await _frames(tester, 2);
          }
          expect(_scroll(tester).pixels, stopped);
          await _scrollTo(tester, 0);
          await _pick(tester, '中途放棄的目標', settle: false);
          panel.notes.remove(id);
          await _frames(tester, 6);
          await _scrollTo(tester, 0);
          for (var i = 0; i < 3; i++) {
            panel.rebuild();
            await _frames(tester, 2);
          }
          expect(_scroll(tester).pixels, 0);
          await _close(tester);
        });
      });
    }

    group('選取後複製（$n 行）', () {
      testWidgets('點一下程式碼後以 Ctrl＋A、Ctrl＋C 全選並複製，得到完整的內容', (tester) async {
        final diff = _Diff.added(n);
        await _open(tester, {_path: diff}, touch: false);
        final at = _at(tester, diff.code(3), 4);
        final mouse = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
        await mouse.up();
        await tester.pump(const Duration(milliseconds: 400));
        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
          return null;
        });
        for (final key in [LogicalKeyboardKey.keyA, LogicalKeyboardKey.keyC]) {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(key);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pump(const Duration(milliseconds: 50));
        }
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null);
        expect(copied, diff.copied(1, n).join('\n'));
        // 捲到哪裡都是選取的樣子，再複製一次內容相同。
        await _toEnd(tester);
        expect(_painted(tester), contains(diff.code(n)));
        expect(await _copy(tester), diff.copied(1, n).join('\n'));
        await _close(tester);
      });

      testWidgets('手機上從選取選單全選後複製', (tester) async {
        final diff = _Diff.added(n);
        await _open(tester, {_path: diff}, touch: true);
        _region(tester).selectAll(SelectionChangedCause.toolbar);
        await _frames(tester, 2);
        expect(await _copy(tester), diff.copied(1, n).join('\n'));
        await _close(tester);
      });

      testWidgets('部分選取一行、跨行、反向拖曳', (tester) async {
        final diff = _Diff.added(n);
        await _open(tester, {_path: diff}, touch: false);
        final (three, nine) = (diff.code(3), diff.code(9));
        await _drag(tester, _at(tester, three, 6), _at(tester, three, 12));
        expect(await _copy(tester), three.substring(6, 12));
        expect(_painted(tester), [three.substring(6, 12)]);
        final expected = [three.substring(6), ...diff.copied(4, 8), nine.substring(0, 11)];
        await _drag(tester, _at(tester, three, 6), _at(tester, nine, 11));
        expect(await _copy(tester), expected.join('\n'));
        expect(_painted(tester), expected);
        await _drag(tester, _at(tester, nine, 11), _at(tester, three, 6));
        expect(await _copy(tester), expected.join('\n'));
        expect(_painted(tester), expected);
        await _drag(tester, _at(tester, three, 12), _at(tester, three, 6));
        expect(await _copy(tester), three.substring(6, 12));
        await _close(tester);
      });

      testWidgets('跨越評論卡片與另一段改動', (tester) async {
        final diff = _Diff.added(n, heads: const [0, 6]);
        await _open(
          tester,
          {_path: diff},
          touch: false,
          before: (panel) {
            panel.note(4, diff, '卡片裡的字', by: '交叉审查');
            panel.note(5, diff, '第二張卡片');
          },
        );
        final (two, nine) = (diff.code(2), diff.code(9));
        final expected = [
          two.substring(3),
          ...diff.copied(3, 4),
          '交叉审查',
          '卡片裡的字',
          ...diff.copied(5, 5),
          '第二張卡片',
          ...diff.copied(6, 8),
          nine.substring(0, 5),
        ].join('\n');
        await _drag(tester, _at(tester, two, 3), _at(tester, nine, 5));
        expect(await _copy(tester), expected);
        await _drag(tester, _at(tester, nine, 5), _at(tester, two, 3));
        expect(await _copy(tester), expected);
        await _drag(tester, _at(tester, '卡片裡的字', 2), _at(tester, nine, 5));
        expect(await _copy(tester), expected.substring(expected.indexOf('卡片裡的字') + 2));
        await _close(tester);
      });

      testWidgets('左右對照：每一列先左後右', (tester) async {
        final rows = [
          for (var i = 1; i <= n ~/ 3; i++) ...['-const old$i = $i;', '+const value$i = $i;', ' const same$i = $i;'],
        ];
        await _open(tester, {_path: _Diff(rows)}, touch: false, width: 900, split: true);
        _region(tester).selectAll(SelectionChangedCause.keyboard);
        await tester.pump();
        String same(int i) => 'const same$i = $i;';
        expect(
          await _copy(tester),
          [
            for (var i = 1; i <= n ~/ 3; i++) ...['const old$i = $i;', 'const value$i = $i;', same(i), same(i)],
          ].join('\n'),
        );
        await _drag(tester, _at(tester, 'const old2 = 2;', 6), _at(tester, 'const value3 = 3;', 8));
        expect(
          await _copy(tester),
          ['old2 = 2;', 'const value2 = 2;', same(2), same(2), 'const old3 = 3;', 'const va'].join('\n'),
        );
        await _close(tester);
      });

      testWidgets('連點兩下選一個詞，按住往下拖照詞延伸', (tester) async {
        final diff = _Diff.added(n);
        await _open(tester, {_path: diff}, touch: false);
        final at = _at(tester, diff.code(5), 8);
        final mouse = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
        await mouse.up();
        await tester.pump(kDoubleTapMinTime);
        await mouse.down(at);
        await tester.pump(const Duration(milliseconds: 20));
        expect(await _copy(tester), 'value5');
        await mouse.moveTo(_at(tester, diff.code(6), 8));
        await tester.pump(const Duration(milliseconds: 20));
        expect(await _copy(tester), 'value5 = 5;\nconst value6');
        await mouse.moveTo(_at(tester, diff.code(4), 8));
        await tester.pump(const Duration(milliseconds: 20));
        expect(await _copy(tester), 'value4 = 4;\nconst value5');
        await mouse.up();
        await tester.pump(const Duration(milliseconds: 400));
        await _close(tester);
      });

      testWidgets('以 Shift 與方向鍵延伸選取', (tester) async {
        final diff = _Diff.added(n);
        await _open(tester, {_path: diff}, touch: false);
        await _drag(tester, _at(tester, diff.code(3), 6), _at(tester, diff.code(3), 12));
        Future<void> shift(LogicalKeyboardKey key) async {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await tester.sendKeyEvent(key);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
          await tester.pump(const Duration(milliseconds: 30));
        }

        await shift(LogicalKeyboardKey.arrowRight);
        expect(await _copy(tester), diff.code(3).substring(6, 13));
        await shift(LogicalKeyboardKey.arrowDown);
        expect(await _copy(tester), '${diff.code(3).substring(6)}\n${diff.code(4).substring(0, 13)}');
        await shift(LogicalKeyboardKey.arrowUp);
        expect(await _copy(tester), diff.code(3).substring(6, 13));
        await _close(tester);
      });

      testWidgets('手機長按選一個詞', (tester) async {
        final diff = _Diff.added(n);
        await _open(tester, {_path: diff}, touch: true);
        final finger = await tester.startGesture(_at(tester, diff.code(5), 8));
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
        await finger.up();
        await _frames(tester, 2);
        expect(await _copy(tester), 'value5');
        // 全選之後按在選取裡：只叫出選單，選取不變。
        _region(tester).selectAll(SelectionChangedCause.toolbar);
        await _frames(tester, 2);
        final again = await tester.startGesture(_at(tester, diff.code(6), 8));
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
        await again.up();
        await _frames(tester, 2);
        expect(await _copy(tester), diff.copied(1, n).join('\n'));
        await _close(tester);
      });
    });
  }

  for (final split in [false, true]) {
    testWidgets('同樣的拖曳，大型與小型改動複製出來的內容相同（${split ? '左右对照' : '上下排列'}）', (tester) async {
      final copies = <int, List<String?>>{};
      for (final n in [60, 400]) {
        // 開頭這幾行相同：新增、刪除、沒變的都有，中間有一張評論卡片，第 7 行起是另一段。
        final diff = _Diff(
          [
            '+const value1 = 1;',
            '-const value2 = 2; // ${'old words ' * 12}',
            '+const value3 = 3;',
            ' const value4 = 4;',
            '-const value5 = 5;',
            '-const value6 = 6;',
            for (var i = 7; i <= n; i++) i.isEven ? '+const value$i = $i;' : ' const value$i = $i;',
          ],
          heads: const [0, 6],
        );
        await _open(
          tester,
          {_path: diff},
          touch: false,
          width: split ? 900 : 460,
          split: split,
          before: (panel) => panel.note(3, diff, '卡片裡的字'),
        );
        Offset at(int line, int offset) => _at(tester, diff.code(line), offset);
        final end = 'const value2 = 2;'.length;
        final spots = [
          at(1, 0),
          at(2, 6),
          at(3, 9),
          at(3, end).translate(60, 0),
          _at(tester, '卡片裡的字', 0).translate(-30, 0),
          _at(tester, '卡片裡的字', 3),
          at(5, end),
          tester.getCenter(find.textContaining('行起').last),
          at(8, 5),
          at(9, end).translate(60, 0),
        ];
        copies[n] = [
          for (final from in spots)
            for (final to in spots)
              if (from != to)
                await () async {
                  await _drag(tester, from, to);
                  return _copy(tester);
                }(),
          // 連點兩下選一個詞，按著往上、往下拖到各處。
          for (final to in spots) await _dragWords(tester, at(4, 8), to),
        ];
        await _close(tester);
      }
      expect(copies[60]!.toSet().length, greaterThan(30));
      for (final (at, small) in copies[60]!.indexed) {
        expect(copies[400]![at], small, reason: '第 $at 個手勢');
      }
    });
  }

  testWidgets('檔案清單捲到一半時開啟大型改動，從頂端開始', (tester) async {
    for (final n in [60, 400]) {
      final diff = _Diff.added(n);
      final panel = await _open(
        tester,
        {_path: diff, for (var i = 0; i < 60; i++) 'src/file$i.ts': diff},
        touch: false,
        open: null,
        before: (panel) => rememberScroll(panel.session, 'changes', 500),
      );
      expect(_scroll(tester).pixels, 500);
      panel.show(_path);
      await _loaded(tester);
      expect(_scroll(tester).pixels, 0, reason: '$n 行');
      panel.show(null);
      await _frames(tester, 3);
      expect(_scroll(tester).pixels, 500, reason: '$n 行');
      await _close(tester);
    }
  });

  group('大型改動的拖曳選取', () {
    testWidgets('手機上拖動選取的把手到邊緣，捲過一個畫面後複製不遺漏', (tester) async {
      final diff = _Diff.added(400);
      await _open(tester, {_path: diff}, touch: true);
      final press = await tester.startGesture(_at(tester, diff.code(5), 8));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
      await press.up();
      await _frames(tester, 4);
      expect(await _copy(tester), 'value5');
      // 把手接在詞尾下面。
      final tail = _at(tester, diff.code(5), diff.code(5).indexOf('value5') + 'value5'.length);
      final bottom = tester.view.physicalSize.height / tester.view.devicePixelRatio;
      final finger = await tester.startGesture(tail + const Offset(8, 18));
      for (var y = tail.dy + 18; y < bottom - 6; y += 40) {
        await finger.moveTo(Offset(tail.dx + 8, y));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await finger.moveTo(Offset(tail.dx + 8, bottom - 4));
      for (var frame = 0; frame < 120; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await finger.up();
      await _frames(tester, 4);
      expect(_scroll(tester).pixels, greaterThan(300));
      final lines = (await _copy(tester))!.split('\n');
      expect(lines.length, greaterThan(50));
      expect(lines.first, diff.code(5).substring(diff.code(5).indexOf('value5')));
      final last = 4 + lines.length;
      expect(lines.sublist(1, lines.length - 1), diff.copied(6, last - 1));
      expect(diff.code(last), startsWith(lines.last));
      await _close(tester);
    });

    for (final down in [true, false]) {
      testWidgets('${down ? '往下' : '往上'}拖到邊緣自動捲動超過一個畫面，中間回收的列不遺漏', (tester) async {
        final diff = _Diff.added(400);
        await _open(tester, {_path: diff}, touch: false);
        if (!down) await _toEnd(tester);
        final start = down ? 3 : 397;
        final view = tester.getRect(
          find.byWidgetPredicate((widget) => widget is Scrollable && widget == _scrollable(tester)),
        );
        final from = _at(tester, diff.code(start), 6);
        final mouse = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
        await tester.pump(const Duration(milliseconds: 20));
        await mouse.moveTo(from.translate(20, down ? 40 : -40));
        await tester.pump(const Duration(milliseconds: 20));
        final edge = Offset(from.dx, down ? view.bottom + 30 : view.top - 30);
        await mouse.moveTo(edge);
        final before = _scroll(tester).pixels;
        for (var i = 0; i < 400; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          if ((_scroll(tester).pixels - before).abs() > 3 * view.height) break;
        }
        expect((_scroll(tester).pixels - before).abs(), greaterThan(3 * view.height));
        // 停在畫面中間的一行。
        final middle = [
          for (var line = 1; line <= 400; line++)
            if (diff.code(line).isNotEmpty && find.text(diff.code(line)).evaluate().isNotEmpty)
              if (_at(tester, diff.code(line), 5).dy case final y when y > view.top + 120 && y < view.bottom - 120)
                line,
        ];
        final end = middle[middle.length ~/ 2];
        await mouse.moveTo(_at(tester, diff.code(end), 5));
        await tester.pump(const Duration(milliseconds: 16));
        await mouse.moveTo(_at(tester, diff.code(end), 5));
        await tester.pump(const Duration(milliseconds: 16));
        await mouse.up();
        await _frames(tester, 2);
        final expected = down
            ? [diff.code(start).substring(6), ...diff.copied(start + 1, end - 1), diff.code(end).substring(0, 5)]
            : [diff.code(end).substring(5), ...diff.copied(end + 1, start - 1), diff.code(start).substring(0, 6)];
        expect((end - start).abs(), greaterThan(60));
        expect(await _copy(tester), expected.join('\n'));
        // 選好之後捲到哪裡都一樣；選取的樣子跟著內容走。
        await _scrollTo(tester, down ? double.maxFinite : 0);
        expect(_painted(tester), isEmpty);
        expect(await _copy(tester), expected.join('\n'));
        await _scrollTo(tester, down ? 0 : double.maxFinite);
        expect(_painted(tester), contains(down ? expected.first : expected.last));
        expect(_painted(tester), isNot(contains(diff.code(down ? 1 : 400))));
        expect(await _copy(tester), expected.join('\n'));
        await _close(tester);
      });
    }

    testWidgets('按著滑鼠用滾輪捲過好幾個畫面', (tester) async {
      final diff = _Diff.added(400);
      await _open(tester, {_path: diff}, touch: false);
      final from = _at(tester, diff.code(3), 6);
      final mouse = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 20));
      final hold = _at(tester, diff.code(9), 3);
      await mouse.moveTo(hold);
      await tester.pump(const Duration(milliseconds: 20));
      for (var i = 0; i < 10; i++) {
        await tester.sendEventToBinding(PointerScrollEvent(position: hold, scrollDelta: const Offset(0, 500)));
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await mouse.up();
      await _frames(tester, 2);
      final lines = (await _copy(tester))!.split('\n');
      expect(lines.length, greaterThan(100));
      expect(lines.first, diff.code(3).substring(6));
      expect(lines.sublist(1, lines.length - 1), diff.copied(4, 3 + lines.length - 2));
      await _close(tester);
    });

    testWidgets('重新選取時換成新的範圍；換檔案後不留著上一個檔案的選取', (tester) async {
      final diff = _Diff.added(400);
      final panel = await _open(tester, {_path: diff, _other: diff}, touch: false);
      _region(tester).selectAll(SelectionChangedCause.keyboard);
      await tester.pump();
      await _toEnd(tester);
      await _drag(tester, _at(tester, diff.code(398), 6), _at(tester, diff.code(398), 11));
      expect(await _copy(tester), 'value');
      await _scrollTo(tester, 0);
      expect(_painted(tester), isEmpty);
      _region(tester).selectAll(SelectionChangedCause.keyboard);
      await tester.pump();
      panel.show(_other);
      await _loaded(tester);
      expect(_painted(tester), isEmpty);
      expect(await _copy(tester), isNull);
      await _close(tester);
    });

    testWidgets('選取著時加上或刪除評論：選取留在同樣的程式碼上', (tester) async {
      final diff = _Diff.added(400);
      final panel = await _open(tester, {_path: diff}, touch: false);
      await _drag(tester, _at(tester, diff.code(5), 6), _at(tester, diff.code(8), 5));
      final expected = [diff.code(5).substring(6), ...diff.copied(6, 7), diff.code(8).substring(0, 5)];
      final id = panel.note(2, diff, '上方多一張卡片');
      await _frames(tester, 3);
      expect(await _copy(tester), expected.join('\n'));
      expect(_painted(tester), expected);
      panel.notes.remove(id);
      await _frames(tester, 3);
      expect(await _copy(tester), expected.join('\n'));
      expect(_painted(tester), expected);
      await _close(tester);
    });
  });

  group('換一種排法，畫面最上面那一行留在原處', () {
    /// 換過之後最上面還是 [before] 那一行，位置也一樣；折成好幾行的一行只剩後面幾行看得到時，整行露出來。
    void same(WidgetTester tester, _Diff diff, ({String code, double top}) before) {
      final now = _topRow(tester, diff);
      expect(now.code, before.code);
      expect(now.top, moreOrLessEquals(before.top > -_half ? before.top : 0, epsilon: 1));
    }

    for (final touch in [true, false]) {
      testWidgets('切換折行，再切回來（${touch ? '手机' : '电脑'}）', (tester) async {
        final diff = _Diff.added(400);
        await _open(tester, {_path: diff}, touch: touch);
        for (final to in [700.0, 5000.0]) {
          await _scrollTo(tester, to);
          final before = _topRow(tester, diff);
          await _wrap(tester, false);
          same(tester, diff, before);
          await _frames(tester, 5);
          same(tester, diff, before);
          await _wrap(tester, true);
          same(tester, diff, before);
          await _frames(tester, 5);
          same(tester, diff, before);
          // 沒有捲動過：來回一趟是原來的位置，不會越切越偏。
          await _wrap(tester, false);
          await _wrap(tester, true);
          same(tester, diff, before);
          // 上面那些行的高度是估的：一路捲回最前面，中間不跳行；估得比實際高時最後一步會先到頂。
          var top = _topRow(tester, diff);
          while (_scroll(tester).pixels > 0) {
            final step = math.min(300.0, _scroll(tester).pixels);
            _scroll(tester).jumpTo(_scroll(tester).pixels - step);
            await tester.pump();
            final moved = _topOf(tester, top.code) - top.top;
            expect(moved, _scroll(tester).pixels > 0 ? moreOrLessEquals(step, epsilon: 1) : lessThan(step + 1));
            top = _topRow(tester, diff);
          }
          expect(top.code, diff.code(1));
        }
        await _close(tester);
      });
    }

    testWidgets('切換後自己捲動，再切回來照新的位置；之後的重建不移動畫面', (tester) async {
      final diff = _Diff.added(400);
      final panel = await _open(tester, {_path: diff}, touch: false);
      await _scrollTo(tester, 4000);
      await _wrap(tester, false);
      await _scrollTo(tester, _scroll(tester).pixels + 900);
      final before = _topRow(tester, diff);
      await _wrap(tester, true);
      same(tester, diff, before);
      await _scrollTo(tester, _scroll(tester).pixels - 700);
      final pixels = _scroll(tester).pixels;
      panel.rebuild();
      await _frames(tester, 3);
      expect(_scroll(tester).pixels, pixels);
      await _close(tester);
    });

    testWidgets('捲到最前面、最後面時切換', (tester) async {
      final diff = _Diff.added(400);
      await _open(tester, {_path: diff}, touch: false);
      await _wrap(tester, false);
      expect(_scroll(tester).pixels, 0);
      await _wrap(tester, true);
      expect(_scroll(tester).pixels, 0);
      await _toEnd(tester);
      final before = _topRow(tester, diff);
      await _wrap(tester, false);
      await _frames(tester, 5);
      // 橫向捲動時一行只有一行高，最後一個畫面放得下更多行：那一行還在畫面裡，最後一行也看得到。
      final view = _view(tester);
      for (final code in [before.code, diff.code(400)]) {
        expect(tester.getRect(find.text(code)).top, inInclusiveRange(view.top, view.bottom));
      }
      await _wrap(tester, true);
      await _frames(tester, 5);
      same(tester, diff, before);
      expect(tester.getRect(find.text(diff.code(400))).bottom, lessThanOrEqualTo(view.bottom));
      await _close(tester);
    });

    testWidgets('上方有評論卡片、正在寫評論', (tester) async {
      final diff = _Diff.added(400);
      await _open(
        tester,
        {_path: diff},
        touch: false,
        before: (panel) => panel
          ..note(3, diff, '前面的評論\n第二行\n第三行')
          ..note(120, diff, '畫面附近的評論'),
      );
      await _write(tester, 8, '寫到一半的評論');
      await _blur(tester);
      await _scrollTo(tester, 4200);
      final before = _topRow(tester, diff);
      await _wrap(tester, false);
      same(tester, diff, before);
      await _wrap(tester, true);
      same(tester, diff, before);
      await _scrollTo(tester, 0);
      expect(_draft(tester), '寫到一半的評論');
      await _close(tester);
    });

    for (final wrap in [true, false]) {
      testWidgets('左右對照與上下排列之間切換（${wrap ? '自动折行' : '横向滚动'}）', (tester) async {
        final diff = _Diff.mixed(400);
        await _open(tester, {_path: diff}, touch: false, width: 800, split: false);
        await _wrap(tester, wrap);
        await _scrollTo(tester, 3000);
        final before = _topRow(tester, diff);
        await _split(tester);
        // 左右對照的一列兩邊各有一行：那一行在最上面那一列裡。
        expect(tester.getRect(find.text(before.code).first).top - _view(tester).top, moreOrLessEquals(0, epsilon: 18));
        await _frames(tester, 5);
        expect(tester.getRect(find.text(before.code).first).top - _view(tester).top, moreOrLessEquals(0, epsilon: 18));
        await _split(tester);
        same(tester, diff, before);
        await _wrap(tester, true);
        await _close(tester);
      });
    }

    testWidgets('小型改動照舊沿用捲動的距離', (tester) async {
      final diff = _Diff.added(60);
      await _open(tester, {_path: diff}, touch: false);
      await _scrollTo(tester, 200);
      await _wrap(tester, false);
      expect(_scroll(tester).pixels, 200);
      await _wrap(tester, true);
      expect(_scroll(tester).pixels, 200);
      await _close(tester);
    });

    testWidgets('5,000 行：切回自動折行時不必排出前面的幾千行', (tester) async {
      final diff = _Diff.added(5000);
      await _open(tester, {_path: diff}, touch: false);
      await _wrap(tester, false);
      _scroll(tester).jumpTo(60005);
      await _frames(tester, 2);
      final before = _topRow(tester, diff);
      var built = 0;
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.widget is Text) built++;
      };
      await _wrap(tester, true);
      debugOnRebuildDirtyWidget = null;
      same(tester, diff, before);
      expect(built, lessThan(1000));
      expect(_mounted(), lessThan(100));
      await _close(tester);
    });
  });

  for (final n in [60, 400]) {
    for (final touch in [true, false]) {
      testWidgets('剛選過程式碼再點行號，評論框直接拿到焦點（$n 行，${touch ? '手机' : '电脑'}）', (tester) async {
        final diff = _Diff.added(n);
        await _open(tester, {_path: diff}, touch: touch);
        if (touch) {
          final finger = await tester.startGesture(_at(tester, diff.code(5), 8));
          await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
          await finger.up();
          await _frames(tester, 3);
        } else {
          await _drag(tester, _at(tester, diff.code(5), 6), _at(tester, diff.code(8), 5));
        }
        expect(await _copy(tester), isNotEmpty);
        // 手機的選取工具列浮在選取範圍上方，點下面的行。
        await tester.tap(find.bySemanticsLabel('评论这一行 12').first);
        await _frames(tester, 3);
        expect(tester.widget<EditableText>(_field).focusNode.hasFocus, isTrue);
        tester.testTextInput.enterText('接著就能打字');
        await tester.pump();
        expect(_draft(tester), '接著就能打字');
        await _close(tester);
      });
    }
  }

  testWidgets('5,000 行：建出來的列數只跟畫面高度有關，全選、捲動與跳轉之後也一樣', (tester) async {
    final diff = _Diff.added(5000);
    // 電腦版 860 高、每行約 18，畫面與上下預先建好的部分合起來約 80 列。
    const limit = 100;
    await _open(tester, {_path: diff}, touch: false, before: (panel) => panel.note(4990, diff, '很後面的目標'));
    expect(_mounted(), lessThan(limit));
    _region(tester).selectAll(SelectionChangedCause.keyboard);
    await _frames(tester, 2);
    var most = _mounted();
    for (var i = 0; i < 40; i++) {
      _scroll(tester).jumpTo(_scroll(tester).pixels + 500);
      await tester.pump(const Duration(milliseconds: 16));
      most = math.max(most, _mounted());
    }
    expect(most, lessThan(limit));
    expect((await _copy(tester))!.split('\n'), hasLength(5001));
    await _scrollTo(tester, 0);

    // 跳到最後面：中間的幾千行不必排出來。
    var built = 0;
    debugOnRebuildDirtyWidget = (element, _) {
      if (element.widget is Text) built++;
    };
    await _pick(tester, '很後面的目標');
    debugOnRebuildDirtyWidget = null;
    _expectSeen(tester, _card('很後面的目標'));
    expect(built, lessThan(2000));
    expect(_mounted(), lessThan(limit));
    await _close(tester);
  });
}
