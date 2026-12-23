// 卡片上答過的那一次等你（權限、提問，或 CLI 自己的選單）：hook 交回決定後 CLI 就接著做，但後端每秒才讀一次它的狀態，
// 卡片收起後還會寫著等你一秒左右；這段時間不再顯示在等你，答完才不會閃一下「在等你」的卡片。
// 對應 web/src/answeredWait.ts（逐行搬）；測試在 test/logic/answered_wait_test.dart（搬自 web/src/answeredWait.test.ts）。

import '../api/models.dart' show ScreenChoices, ScreenWait;

/// 記下答的時候 CLI 在等你的開始時間（`cli.since`；還沒讀到在等你時沒有）。`menu`：答的是 CLI 自己的選單（例如換模型
/// 時的確認）。
class AnsweredWait {
  const AnsweredWait({this.since, this.menu = false, this.screen});

  final int? since;
  final bool menu;

  /// 在卡片的選項上作答時那一個請求（[screenRequestKey]：問句、內容與選項文字，不含游標）：同一次等你換成另一個請求的面板
  /// （多步面板的下一步）時，那是新的問題，寬限隨即結束。
  final String? screen;
}

/// 一個請求的樣子：問句、內容與各選項的文字，不含游標位置（執行內核逐鍵移動游標時，畫面指紋每一下都換，請求還是同一個；
/// 對應後端的 `same_request`）。
String screenRequestKey(ScreenChoices choices) => [
  choices.title,
  ...choices.lines,
  '\u0000',
  for (final option in choices.options) '${option.action ?? ''}\u0001${option.label}',
].join('\n');

/// 作答之後，同一次等你換成了另一個請求、讀得出選項的面板：寬限結束，卡片照新的面板列出。游標移動後重畫的同一個請求不算。
bool nextPanelAfterAnswer(AnsweredWait? answered, ScreenWait? screen) {
  final sent = answered?.screen;
  final choices = screen?.choices;
  return sent != null && choices != null && screenRequestKey(choices) != sent;
}

/// 答過之後最多這麼久還寫著在等你，就當成決定沒交到，照常顯示在等你。
const answeredGrace = Duration(milliseconds: 5000);

/// CLI 還寫著在等你，但等的是卡片上剛答過的那一次：這段時間當成在工作。答的時候還沒讀到在等你的，接著讀到的也算（是
/// 同一次，只是晚讀到）；CLI 做完又在等你（開始時間變了）就是新的一次。
bool resumingAfterAnswer(AnsweredWait? answered, bool waiting, int? since) =>
    answered != null && waiting && (answered.since == null || answered.since == since);

/// 答完之後、CLI 回報新的狀態之前算不算在工作：審批、提問答完 CLI 就接著做，算在工作；CLI 自己的選單（例如換模型時的
/// 確認）選完多半回到空閒，不算（不然輸入卡先亮一兩秒的停止鍵）。兩種都不再顯示在等你。
bool workingAfterAnswer(AnsweredWait? answered, bool resuming) => resuming && !(answered?.menu ?? false);
