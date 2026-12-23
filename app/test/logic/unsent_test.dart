// 搬自 web/src/unsent.test.ts（預期值不改）：送出的訊息是不是還在 CLI 的輸入框裡。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/codex_screen.dart' show codexInput;
import 'package:tap_code/logic/unsent.dart';

// Codex 0.166 的主畫面（tmux 裡實際看到的，100×30，上面的空白列省略）。
List<String> codex(List<String> input) => [
  '  >_ OpenAI Codex (v0.166.0)',
  '     /work/app',
  '',
  ...input,
  '',
  '  GPT-5.5 default · /work/app',
  '  ? for shortcuts                                                         ⚠ 2 warnings · f2 to view',
];

// Claude Code 的輸入框（上下各一條分隔線）。
List<String> claude(List<String> input) => [
  '❯ 先前的提问',
  '',
  '⏺ 已完成。',
  '',
  '────────────────────────────────────────',
  ...input,
  '────────────────────────────────────────',
  '  ⏵⏵ accept edits on (shift+tab to cycle)',
];

void main() {
  group('送出的訊息是不是還在 CLI 的輸入框裡', () {
    test('讀出 Codex 輸入框的文字：折行與多行接起來，選單不算', () {
      expect(codexInput(codex(['› Ask Codex to do anything'])), 'Ask Codex to do anything');
      expect(
        codexInput(codex(['› 修复登录页的按钮 and make the header sticky 这是一段很长的文字，用来看输入框怎么折行，这是一段很', '  长的文字，用来看输入框怎么折行'])),
        '修复登录页的按钮 and make the header sticky 这是一段很长的文字，用来看输入框怎么折行，这是一段很\n长的文字，用来看输入框怎么折行',
      );
      expect(
        codexInput(codex(['› 第一行：修复登录页', '  第二行：把标题固定在顶部', '  第三行：再跑一次测试'])),
        '第一行：修复登录页\n第二行：把标题固定在顶部\n第三行：再跑一次测试',
      );
      // 提問的選單（游標列「› 1. …」）：不是輸入框。
      expect(codexInput(['  Question 1/1 (1 unanswered)', '  Which color?', '', '› 1. Red', '  2. Blue']), isNull);
      expect(codexInput(['no prompt here']), isNull);
    });

    test('Codex：輸入框裡還是這則訊息才算，折行的中文也對得上', () {
      const long = '修复登录页的按钮 and make the header sticky 这是一段很长的文字，用来看输入框怎么折行，这是一段很长的文字，用来看输入框怎么折行';
      final wrapped = codex(['› 修复登录页的按钮 and make the header sticky 这是一段很长的文字，用来看输入框怎么折行，这是一段很', '  长的文字，用来看输入框怎么折行']);
      expect(stillInInput('codex', wrapped, long), isTrue);
      // 送出去了：輸入框回到提示。
      expect(stillInInput('codex', codex(['› Ask Codex to do anything']), long), isFalse);
      // 畫面上是 Codex 的提問選單：讀不到輸入框，不提醒。
      expect(stillInInput('codex', ['› 1. Red', '  2. Blue'], 'question'), isFalse);
      // 長的貼上被收成標記。
      final pasted = List.generate(60, (index) => '第$index行 贴上的内容').join('\n');
      expect(stillInInput('codex', codex(['› [Pasted Content 2270 chars]']), pasted), isTrue);
      // 短訊息遇到別的貼上標記不算。
      expect(stillInInput('codex', codex(['› [Pasted Content 2270 chars]']), '你好'), isFalse);
    });

    test('Claude Code：照輸入框（分隔線下的「❯ 」）判斷，對話裡的同一句不算', () {
      expect(stillInInput('claude', claude(['❯ 修复登录页的按钮']), '修复登录页的按钮'), isTrue);
      expect(stillInInput('claude', claude(['❯ 第一行', '  第二行']), '第一行\n第二行'), isTrue);
      // 已經送出：輸入框空了，上面對話裡的那一句不算。
      expect(stillInInput('claude', claude(['❯ ']), '先前的提问'), isFalse);
      expect(stillInInput('claude', claude(['❯ [Pasted text #1 +40 lines]']), 'a\n' * 40), isTrue);
      // 畫面上沒有輸入框（例如權限選單）：不提醒。
      expect(stillInInput('claude', ['  Do you want to proceed?', '❯ 1. Yes', '  2. No'], 'x'), isFalse);
      // 終端、其他 CLI 不判斷。
      expect(stillInInput('shell', claude(['❯ ls']), 'ls'), isFalse);
      // Claude Code 刪掉單行貼上裡看不見的字元、停在輸入框等再按一次回車：輸入框裡少了這些字元仍認得出來。
      expect(stillInInput('claude', claude(['❯ 请看这段说明再回复']), '\u200B请看\u2060这段说明\uFEFF再回复'), isTrue);
    });
  });

  test('withoutObjects 拿掉物件替代字元（U+FFFC），其他照舊', () {
    expect(withoutObjects('看\uFFFC这张\uFFFC图'), '看这张图');
    expect(withoutObjects('没有'), '没有');
  });
}
