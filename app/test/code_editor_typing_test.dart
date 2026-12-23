// 程式碼編輯器打得快時不重複、不漏字。用照 iOS 引擎寫的假輸入法（fake_ime.dart，跟終端直接鍵入的
// terminal_typing_test.dart 共用）：編輯器送出的值（套了規則、游標換到下一行、實體鍵盤的退格）尚未到達平台時，輸入法
// 接著在舊的字上打字、退格、拼音組字與選字、預測列插入一個詞、自動修正換掉前一個詞。每一種都照六種步調跑：每打一個字
// 平台都收到（慢打）、平台一直沒收到、平台晚一步才收到、平台隔一步收到、兩步併成一批送出、一批裡前一步照舊的值而後一步
// 照收到的值。內容與游標都要跟慢打一樣；最後平台收到所有的值之後，輸入法手上是游標那一行，接著打的字落在游標處。以前
// 收整個值、跟最後送出的值比，平台尚未收到時把輸入法手上的舊字當成新打的：換行後接著打，上一行再出現一次；自動補上的
// 引號、右括號被換掉；退格被吃掉或還原；平台最後收到的是舊的值。
// 另有固定種子的隨機按鍵序列（字母、引號、括號、換行、退格、拼音、預測列），照四種隨機的平台步調打，跟慢打比內容、
// 游標與平台最後的值（修正時這樣找出六種挑錯「改之前的值」的情況；舊的程式 400 個種子有 393 個不一致）。
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/code_editor.dart';

import 'code_editor_test.dart' show focusAt, host, settle;
import 'fake_ime.dart';
import 'pages_fakes.dart' show phone1x;

/// 拼音的音節分隔（U+2006）。
final gap = String.fromCharCode(0x2006);

/// 一步：輸入法的一次改動，或實體鍵盤的一個鍵（編輯器自己處理，不經輸入法）。
class Step {
  Step.ime(void Function(FakeIme ime) this.ime) : key = null;
  Step.key(LogicalKeyboardKey this.key) : ime = null;

  final void Function(FakeIme ime)? ime;
  final LogicalKeyboardKey? key;
}

/// 逐字打 [text]（每個字一次 insertText，換行也是）。
List<Step> keys(String text) => [for (final char in text.split('')) Step.ime((ime) => ime.insertText(char))];

/// 螢幕鍵盤的退格。
Step get backspace => Step.ime((ime) => ime.deleteBackward());

/// 拼音組字：每一個值是一次 setMarkedText。
List<Step> marks(List<String> values) => [for (final value in values) Step.ime((ime) => ime.setMarkedText(value))];

/// 平台什麼時候收到編輯器送出的值。
enum Pace {
  slow('每一步平台都收到'),
  fast('平台一直沒收到'),
  lagging('平台晚一步收到'),
  alternate('平台隔一步收到'),
  batched('兩步併成一批'),
  mixed('兩步併成一批，中間收到');

  const Pace(this.label);
  final String label;
}

typedef Scenario = ({String name, String text, int at, String? language, List<Step> steps, String expected, int caret});

const nested = '{\n  "a": 1,\n  "b": [\n    2\n  ]\n}';

final scenarios = <Scenario>[
  (
    name: 'JSON 一行：引號與括號自動補上另一半、跳過補上的那一半',
    text: '',
    at: 0,
    language: 'json',
    steps: keys('"key": [1, "a"],'),
    expected: '"key": [1, "a"],',
    caret: 16,
  ),
  (
    name: '換行照縮排、在括號中間拆成三行：上一行不再打一次',
    text: '',
    at: 0,
    language: 'json',
    steps: keys('{\n"a": 1,\n"b": [\n2'),
    expected: nested,
    caret: nested.indexOf('2') + 1,
  ),
  (
    name: '退格連按：刪字、行首空白退一層、接回上一行',
    text: 'ab\n  cd',
    at: 7,
    language: null,
    steps: [for (var index = 0; index < 5; index++) backspace],
    expected: 'a',
    caret: 1,
  ),
  (
    name: '括號裡打字再退格：自動補上的右括號留著，最後一對一起刪',
    text: '',
    at: 0,
    language: 'json',
    steps: [...keys('f(x'), backspace, backspace],
    expected: 'f',
    caret: 1,
  ),
  (
    name: '拼音：自動補上的引號裡組字、選字，跳過引號再組字，組字中退格',
    text: '',
    at: 0,
    language: 'json',
    steps: [
      ...keys('"'),
      ...marks(['n', 'ni', 'ni${gap}h', 'ni${gap}ha', 'ni${gap}hao']),
      Step.ime((ime) => ime.insertText('你好')),
      ...keys('"'),
      ...marks(['s', 'sh', 'shi', 'shi${gap}j', 'shi${gap}ji', 'shi${gap}jie', 'shi${gap}ji', 'shi${gap}jie']),
      Step.ime((ime) => ime.insertText('世界')),
    ],
    expected: '"你好"世界',
    caret: 6,
  ),
  (
    name: '預測列插入一個詞、自動修正換掉前一個詞',
    text: '',
    at: 0,
    language: 'json',
    steps: [
      ...keys('"'),
      Step.ime((ime) => ime.insertText('hello ')),
      ...keys('wrold'),
      Step.ime((ime) => ime.replaceBefore(5, 'world')),
      ...keys(' teh'),
      Step.ime((ime) => ime.replaceBefore(3, 'the')),
      ...keys('"'),
    ],
    expected: '"hello world the"',
    caret: 17,
  ),
  (
    name: '實體鍵盤的退格（編輯器自己刪）之後接著打',
    text: '',
    at: 0,
    language: null,
    steps: [...keys('abc'), Step.key(LogicalKeyboardKey.backspace), ...keys('de')],
    expected: 'abde',
    caret: 4,
  ),
];

/// 照 [pace] 的步調打 [scenario] 的每一步，再檢查內容、游標，與平台收到所有值之後接著打的字。
Future<void> play(WidgetTester tester, Scenario scenario, Pace pace) async {
  await phone1x(tester);
  final controller = CodeEditorController(text: scenario.text);
  await tester.pumpWidget(host(controller, language: scenario.language));
  await focusAt(tester, controller, scenario.at);
  final ime = FakeIme(tester)..receive();
  expect(ime.text.startsWith('\u200b'), isTrue);
  // 每一步開始前，編輯器已送出幾個值（「晚一步收到」收到上一步開始前送出的）。
  final marks = <int>[];
  for (var index = 0; index < scenario.steps.length; index++) {
    switch (pace) {
      case Pace.lagging when index > 0:
        ime.receiveUpTo(marks[index - 1]);
      case Pace.alternate when index.isEven:
      case Pace.mixed when index.isOdd:
        ime.receive();
      default:
    }
    marks.add(ime.sent);
    final step = scenario.steps[index];
    final key = step.key;
    if (key != null) {
      await ime.flush();
      await tester.sendKeyEvent(key);
      await tester.pump();
    } else {
      step.ime!(ime);
    }
    // 併成一批：兩步之後才送給框架。
    final batch = pace == Pace.batched || pace == Pace.mixed;
    if (!batch || index.isOdd) await ime.flush();
    if (pace == Pace.slow) ime.receive();
  }
  await ime.flush();
  expect(controller.text, scenario.expected);
  expect(controller.selection, TextSelection.collapsed(offset: scenario.caret));
  expect(controller.isComposing, isFalse);
  // 平台收到編輯器送出的所有值：輸入法手上是游標那一行，接著打的字落在游標處。
  ime.receive();
  final line = scenario.expected.lastIndexOf('\n', scenario.caret - 1) + 1;
  expect(ime.text, '\u200b${scenario.expected.substring(line).split('\n').first}');
  expect(ime.selection, TextSelection.collapsed(offset: scenario.caret - line + 1));
  ime.insertText('!');
  await ime.flush();
  expect(controller.text, scenario.expected.replaceRange(scenario.caret, scenario.caret, '!'));
  expect(controller.selection, TextSelection.collapsed(offset: scenario.caret + 1));
  await settle(tester);
}

/// 輸入法本來就無從通知這邊的按鍵（見 lib/ui/code_editor.dart 開頭）：退格時輸入法的游標在最前面；打的字是輸入法手上
/// 舊組字的開頭（換上之後字沒變，或跟退格分不出來）。照這兩種計數，次數跟慢打不同的那一次不比。
var unnotified = 0;

void _insert(FakeIme ime, String text) {
  final marked = ime.marked;
  if (marked.isValid && !marked.isCollapsed && marked.textInside(ime.text).startsWith(text)) unnotified++;
  ime.insertText(text);
}

void _delete(FakeIme ime) {
  if (ime.caret == 0 && ime.selection.isCollapsed) unnotified++;
  ime.deleteBackward();
}

/// [length] 步以上的隨機按鍵：字母、引號、括號、換行、空白、退格、拼音組字與選字、預測列插入一個詞。
List<Step> randomSteps(Random random, int length) {
  const chars = 'ab"(){}[],: \n';
  final steps = <Step>[];
  while (steps.length < length) {
    final pick = random.nextInt(20);
    if (pick < 12) {
      final char = chars[random.nextInt(chars.length)];
      steps.add(Step.ime((ime) => _insert(ime, char)));
    } else if (pick < 15) {
      steps.add(Step.ime(_delete));
    } else if (pick < 17) {
      steps.addAll(marks(['n', 'ni', 'ni${gap}h']));
      steps.add(Step.ime((ime) => _insert(ime, '你好')));
    } else if (pick < 18) {
      steps.add(Step.ime((ime) => _insert(ime, 'word ')));
    } else if (pick < 19) {
      steps.add(Step.ime((ime) => _insert(ime, 'x')));
      steps.add(Step.ime((ime) => _insert(ime, 'y')));
    } else {
      steps.addAll(marks(['a', 'ab', 'a']));
      steps.add(Step.ime((ime) => _insert(ime, '啊')));
    }
  }
  return steps;
}

/// 照隨機的平台步調打 [steps]：0 是慢打；1 是平台一直沒收到；2 是每一步一半的機會收到最早的一個；3 是每一步收到零到
/// 兩個、一半的機會併成一批；4 是四分之一的機會全部收到。2、3 最多落後 6 個值。
Future<({String text, int caret, String ime, int imeCaret, int unnotified})> replay(
  WidgetTester tester,
  List<Step> steps,
  int pace,
  Random random,
  String? language,
) async {
  unnotified = 0;
  await phone1x(tester);
  final controller = CodeEditorController(text: 'q\n');
  await tester.pumpWidget(host(controller, language: language));
  await focusAt(tester, controller, 2);
  final ime = FakeIme(tester)..receive();
  for (final step in steps) {
    switch (pace) {
      case 2:
        if (random.nextBool()) ime.receiveNext();
      case 3:
        for (var count = random.nextInt(3); count > 0; count--) {
          ime.receiveNext();
        }
      case 4:
        if (random.nextInt(4) == 0) ime.receive();
    }
    while (ime.unreceived > 6 && (pace == 2 || pace == 3)) {
      ime.receiveNext();
    }
    step.ime!(ime);
    if (pace != 3 || random.nextBool()) await ime.flush();
    if (pace == 0) ime.receive();
  }
  await ime.flush();
  ime.receive();
  final result = (
    text: controller.text,
    caret: controller.selection.extentOffset,
    ime: ime.text,
    imeCaret: ime.caret,
    unnotified: unnotified,
  );
  await settle(tester);
  return result;
}

void main() {
  for (final scenario in scenarios) {
    group(scenario.name, () {
      for (final pace in Pace.values) {
        testWidgets(pace.label, (tester) => play(tester, scenario, pace));
      }
    });
  }

  group('隨機的按鍵序列：內容、游標與平台最後的值跟慢打一樣', () {
    // 20 個種子（JSON 與純文字各半）：舊的程式幾乎每個種子都不一致，六種挑錯的情況另有上面固定的情境逐一驗。
    for (var seed = 0; seed < 20; seed++) {
      testWidgets('種子 $seed', (tester) async {
        final steps = randomSteps(Random(seed), 30);
        final language = seed.isEven ? 'json' : null;
        final slow = await replay(tester, steps, 0, Random(seed), language);
        for (var pace = 1; pace <= 4; pace++) {
          final other = await replay(tester, steps, pace, Random(seed * 7 + pace), language);
          if (other.unnotified != slow.unnotified) continue;
          expect(
            (other.text, other.caret, other.ime, other.imeCaret),
            (slow.text, slow.caret, slow.ime, slow.imeCaret),
            reason: '步調 $pace',
          );
        }
      });
    }
  });
}
