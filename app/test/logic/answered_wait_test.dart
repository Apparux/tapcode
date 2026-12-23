// 搬自 web/src/answeredWait.test.ts：同一批案例、同樣的預期值。網頁端沒寫的欄位（`{}`）這裡是不帶參數的 AnsweredWait。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart' show ScreenWait;
import 'package:tap_code/logic/answered_wait.dart';

void main() {
  group('resumingAfterAnswer', () {
    test('卡片上答过的那一次等你：CLI 还写着在等你时当成在工作', () {
      expect(resumingAfterAnswer(const AnsweredWait(since: 100), true, 100), isTrue);
    });

    test('答的时候还没读到在等你：接着读到的也算同一次', () {
      expect(resumingAfterAnswer(const AnsweredWait(), true, 250), isTrue);
    });

    test('CLI 做完又在等你（开始时间变了）：是新的一次', () {
      expect(resumingAfterAnswer(const AnsweredWait(since: 100), true, 900), isFalse);
    });

    test('没有答过，或 CLI 不在等你', () {
      expect(resumingAfterAnswer(null, true, 100), isFalse);
      expect(resumingAfterAnswer(const AnsweredWait(since: 100), false, 100), isFalse);
    });
  });

  group('workingAfterAnswer', () {
    test('答完審批、提問：CLI 回報新狀態之前算在工作', () {
      expect(workingAfterAnswer(const AnsweredWait(since: 100), true), isTrue);
    });

    test('選完 CLI 自己的選單（換模型時的確認）：多半回到空閒，不算在工作', () {
      expect(workingAfterAnswer(const AnsweredWait(since: 100, menu: true), true), isFalse);
    });

    test('不是答完之後的那一段：不算', () {
      expect(workingAfterAnswer(const AnsweredWait(since: 100), false), isFalse);
      expect(workingAfterAnswer(null, false), isFalse);
    });
  });

  test('请求的样子不含游标：游标移动后的同一请求不算下一步，换了选项或问句才算', () {
    ScreenWait screen(String fp, {int cursor = 0, String title = 'Run this command?', List<String>? labels}) =>
        ScreenWait.fromJson({
          'fingerprint': fp,
          'generation': 1,
          'lines': const <String>[],
          'cols': 120,
          'choices': {
            'title': title,
            'lines': ['git status'],
            'options': [
              for (final label in labels ?? const ['Yes', 'No']) {'label': label},
            ],
            'cursor': cursor,
          },
        });
    final sent = screen('fp-1');
    final answered = AnsweredWait(since: 5, screen: screenRequestKey(sent.choices!));
    expect(nextPanelAfterAnswer(answered, screen('fp-1b', cursor: 1)), isFalse);
    expect(nextPanelAfterAnswer(answered, screen('fp-2', labels: const ['Yes', 'No', 'Always'])), isTrue);
    expect(nextPanelAfterAnswer(answered, screen('fp-3', title: 'Explain why?')), isTrue);
    expect(nextPanelAfterAnswer(const AnsweredWait(since: 5), screen('fp-2')), isFalse);
  });
}
