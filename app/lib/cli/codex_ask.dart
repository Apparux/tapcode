// Codex 的提問（request_user_input）在 App 上的回答：等你的卡片上的答案換成在它終端裡怎麼選（見
// state/cli_menu_controller.dart 的 answerQuestions）。Codex 每題是單選，另有「None of the above」加說明。
// 對應 web/src/cli/codex/ask.ts（逐行搬）；測試在 test/logic/codex_ask_test.dart（搬自 web/src/cli/codex/ask.test.ts）。
// Dart 的 trim 比 JS 多去掉 U+0085（NEL），寫在「其他」的字頭尾是它時結果不同；卡片上打得出來的字不會這樣。
import '../api/models.dart' show ApprovalQuestion;
import '../state/cli_menu_controller.dart' show QuestionAnswer;

/// 選了選項的選那一項；寫在「其他」的寫進「None of the above」的說明；沒答的不回答。
List<QuestionAnswer> codexAnswers(List<ApprovalQuestion> questions, Map<String, Object> answers) => [
  for (final question in questions) _answer(question, answers[question.question]),
];

QuestionAnswer _answer(ApprovalQuestion question, Object? value) {
  final text = (value is List ? value.join(', ') : (value is String ? value : '')).trim();
  if (text.isEmpty) return (label: null, note: null);
  return question.options.any((option) => option.label == text) ? (label: text, note: null) : (label: null, note: text);
}
