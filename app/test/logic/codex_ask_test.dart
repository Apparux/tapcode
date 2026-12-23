// 搬自 web/src/cli/codex/ask.test.ts：同一批案例、同樣的預期值。網頁端的 `{}`（不回答）這裡是兩個欄位都是 null 的 record。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/codex_ask.dart';
import 'package:tap_code/logic/transcript.dart';

final questions = [
  ApprovalQuestion.fromJson({
    'question': 'Which color do you prefer?',
    'header': 'Color',
    'multiSelect': false,
    'options': [
      {'label': 'Red', 'description': 'Choose red.'},
      {'label': 'Blue'},
    ],
  }),
  ApprovalQuestion.fromJson({
    'question': 'Anything else?',
    'multiSelect': false,
    'options': [
      {'label': 'No'},
    ],
  }),
];

void main() {
  group('Codex 提問的回答', () {
    test('選項照名稱選，其他的寫進 None of the above 的說明', () {
      expect(codexAnswers(questions, {'Which color do you prefer?': 'Blue', 'Anything else?': '  要深一点的颜色  '}), [
        (label: 'Blue', note: null),
        (label: null, note: '要深一点的颜色'),
      ]);
    });

    test('沒答的那一題選 None of the above、不寫說明', () {
      expect(codexAnswers(questions, {'Which color do you prefer?': 'Red'}), [
        (label: 'Red', note: null),
        (label: null, note: null),
      ]);
    });
  });

  group('提問答過了沒有', () {
    test('紀錄裡那一步有結果才算', () {
      List<Item> items(bool result) => [
        StepsItem(
          key: 's',
          steps: [
            ToolStep(
              key: 't',
              id: 'call_1',
              name: 'request_user_input',
              summary: '',
              result: result ? ResultEvent(id: 'call_1', ok: true) : null,
            ),
          ],
        ),
      ];
      expect(toolAnswered(items(false), 'call_1'), isFalse);
      expect(toolAnswered(items(true), 'call_1'), isTrue);
      expect(toolAnswered(items(true), 'call_2'), isFalse);
    });
  });
}
