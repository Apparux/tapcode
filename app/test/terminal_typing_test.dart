// 直接鍵入打得快時不重複、不漏字。用照 iOS 引擎（FlutterTextInputPlugin.mm）寫的假輸入法：送出後清回
// 輸入框的通知尚未到達平台時，接著打字、退格、拼音選字、預測列選詞、從鍵盤貼上、自動修正，終端只收到每個字一次。以前
// 照整個值算，模擬器上用 idb 的 `text` 快速打 `echo` 時，終端裡是 `eecechecho`。會話的主終端與右側欄的附屬終端共用
// 同一個 TerminalStage（直接鍵入的輸入框是 pages/session/terminal_view.dart 的 _TerminalInput）。假輸入法在 fake_ime.dart
// （跟程式碼編輯器的 code_editor_typing_test.dart 共用）。
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/terminal_typing.dart';
import 'package:tap_code/state/session_terminal.dart';

import 'fake_ime.dart';
import 'login_test.dart' show phone, wrap;
import 'terminal_view_test.dart' show bytes, stage;

/// 拼音的音節分隔（U+2006）。
final gap = String.fromCharCode(0x2006);

const del = ('\x7f', false);

/// 終端那一行收到這些字之後的樣子：DEL 刪掉最後一個字，其餘照順序接上。
String typed(List<(String, bool)> sent, [String start = '']) {
  final chars = start.characters.toList();
  for (final (data, _) in sent) {
    for (final char in data.characters) {
      if (char == '\x7f') {
        if (chars.isNotEmpty) chars.removeLast();
      } else {
        chars.add(char);
      }
    }
  }
  return chars.join();
}

void main() {
  late List<(String, bool)> sent;
  late FakeIme ime;

  late SessionTerminal terminal;

  /// [bracketed]：CLI 開啟括號粘貼（`ESC [ ? 2004 h`）。
  Future<void> open(WidgetTester tester, {bool bracketed = false}) async {
    await phone(tester);
    terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes(bracketed ? '\$ \x1b[?2004h' : '\$ '));
    final focus = FocusNode();
    addTearDown(focus.dispose);
    sent = [];
    await tester.pumpWidget(
      wrap(
        stage(
          terminal: terminal,
          focus: focus,
          direct: true,
          onInput: (data, {typed = false}) => sent.add((data, typed)),
        ),
        Brightness.light,
      ),
    );
    focus.requestFocus();
    await tester.pump();
    ime = FakeIme(tester)..receive();
    expect(ime.text, typingPlaceholder);
  }

  testWidgets('打得快：清回的通知尚未到達平台時接著打，每個字只送一次', (tester) async {
    await open(tester);
    // 每打一個字平台送一則，框架清回輸入框的通知一直沒到（以前送出 e、ec、ech、echo）。
    for (final char in 'echo'.split('')) {
      ime.insertText(char);
      await ime.flush();
    }
    expect(sent, [('e', true), ('c', true), ('h', true), ('o', true)]);
    // 清回生效之後照常；同一批裡有好幾個改動也一樣。
    ime.receive();
    ime.insertText(' ');
    await ime.flush();
    ime
      ..insertText('h')
      ..insertText('i');
    await ime.flush();
    ime.receive();
    ime.insertText('!');
    await ime.flush();
    await tester.testTextInput.receiveAction(TextInputAction.send);
    expect(typed(sent), 'echo hi!\r');
    expect(sent.map((item) => item.$1), ['e', 'c', 'h', 'o', ' ', 'h', 'i', '!', '\r']);
  });

  testWidgets('打得快時按退格：刪掉的字、看不見的字都只送一個 DEL', (tester) async {
    await open(tester);
    ime
      ..insertText('a')
      ..insertText('b');
    await ime.flush();
    for (var index = 0; index < 3; index++) {
      ime.deleteBackward();
      await ime.flush();
    }
    // 清回生效：再按退格刪的是看不見的字。
    ime.receive();
    ime.deleteBackward();
    await ime.flush();
    expect(sent, [('a', true), ('b', true), del, del, del, del]);
    expect(typed(sent, 'git '), 'gi');
    // 表情整個刪掉，只送一個 DEL。
    ime.receive();
    ime.insertText('👍');
    await ime.flush();
    ime.deleteBackward();
    await ime.flush();
    expect(sent.skip(6), [('👍', true), del]);
  });

  testWidgets('拼音：組字中不送，選字只送選定的字；選字之後接著組下一個字也不重複', (tester) async {
    await open(tester);
    for (final marked in ['n', 'ni', 'ni${gap}h', 'ni${gap}ha', 'ni${gap}hao']) {
      ime.setMarkedText(marked);
      await ime.flush();
    }
    expect(sent, isEmpty);
    ime.insertText('你好');
    await ime.flush();
    // 清回的通知尚未到達平台時接著組字、選字。
    ime.setMarkedText('s');
    await ime.flush();
    ime.setMarkedText('shi');
    await ime.flush();
    expect(sent, [('你好', true)]);
    ime.insertText('世');
    await ime.flush();
    ime.receive();
    ime.setMarkedText('j');
    await ime.flush();
    // 組字中按退格：組字範圍變短，不送 DEL。
    ime.setMarkedText('');
    await ime.flush();
    ime.setMarkedText('j');
    await ime.flush();
    ime.insertText('界');
    await ime.flush();
    expect(sent, [('你好', true), ('世', true), ('界', true)]);
  });

  testWidgets('預測列選詞、自動修正、從鍵盤貼上：只送一次，換掉的字先送 DEL', (tester) async {
    await open(tester);
    // 預測列：一次插入一個詞。
    ime.insertText('hello ');
    await ime.flush();
    ime.receive();
    // 打兩個字之後、清回尚未到達平台時點預測列：輸入法把「wo」換成「world」，只送多出來的「rld」。
    ime
      ..insertText('w')
      ..insertText('o');
    await ime.flush();
    ime.replace(const TextRange(start: 2, end: 4), 'world');
    await ime.flush();
    ime.receive();
    expect(typed(sent), 'hello world');
    // 自動修正：「teh」換成「the」，送兩個 DEL 再送「he」。
    for (final char in ' teh'.split('')) {
      ime.insertText(char);
    }
    await ime.flush();
    ime.replace(const TextRange(start: 3, end: 6), 'the');
    await ime.flush();
    expect(sent.skip(sent.length - 3), [del, del, ('he', true)]);
    expect(typed(sent), 'hello world the');
    // 從鍵盤貼上多行的字、CLI 沒開括號粘貼：一次送出，換行換成回車。
    ime.receive();
    ime.insertText('ls\npwd');
    await ime.flush();
    expect(sent.last, ('ls\rpwd', true));
    expect(typed(sent), 'hello world thels\rpwd');
  });

  testWidgets('從鍵盤貼上多行的字：CLI 開啟括號粘貼時包起來，不會貼上就執行；單獨的回車、不含換行的多字照舊', (tester) async {
    await open(tester, bracketed: true);
    // 鍵盤的「粘贴」：一次插入多行的字。
    ime.insertText('git status\nls -la\n');
    await ime.flush();
    expect(sent, [('\x1b[200~git status\rls -la\r\x1b[201~', true)]);
    // 打過的字選起來再貼上（換掉打過的字）：刪掉的字照舊先送 DEL，再送包起來的字。
    ime.receive();
    ime
      ..insertText('a')
      ..insertText('b');
    await ime.flush();
    ime.replace(const TextRange(start: 2, end: 4), 'x\ny');
    await ime.flush();
    expect(sent.skip(1), [('a', true), ('b', true), del, del, ('\x1b[200~x\ry\x1b[201~', true)]);
    // 單獨的換行（插入一個換行、按送出鍵）照舊送回車；不含換行的多字、表情照舊逐字送；組字中的字不送。
    sent.clear();
    ime.receive();
    ime.insertText('\n');
    await ime.flush();
    await tester.testTextInput.receiveAction(TextInputAction.send);
    ime.receive();
    ime.insertText('hello ');
    await ime.flush();
    ime.insertText('👍');
    await ime.flush();
    ime.setMarkedText('ni');
    await ime.flush();
    ime.insertText('你好');
    await ime.flush();
    expect(sent, [('\r', true), ('\r', false), ('hello ', true), ('👍', true), ('你好', true)]);
    // CLI 關掉括號粘貼之後：照 pasteData 不包，換行換成回車。
    sent.clear();
    terminal.write(bytes('\x1b[?2004l'));
    ime.receive();
    ime.insertText('a\nb');
    await ime.flush();
    expect(sent, [('a\rb', true)]);
  });

  testWidgets('Windows 引擎要求：TextInput.setClient 必須帶上目前視窗的 viewId', (tester) async {
    await open(tester);
    expect(tester.testTextInput.setClientArgs?['viewId'], tester.view.viewId);
    expect(tester.testTextInput.setClientArgs?['enableDeltaModel'], isTrue);
  });
}
