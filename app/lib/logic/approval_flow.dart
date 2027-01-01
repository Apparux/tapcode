// 等你卡片上按下一個決定之後怎麼做：會話頁（pages/session/session_screen.dart 的 `_decide`）與團隊頁的審批卡
// （pages/team/team_page.dart）共用同一份判斷，確保團隊卡與會話頁都能正確送出提問答案並處理各 CLI 的拒絕行為。
// 各 CLI 不一樣的地方照適配器問（`questions`、`releaseToTerminal`、`stopAfterDeny`），不照 CLI 的 ID 分支。
// 另有 agy 的終端畫面審批（`Approval.screen`）：後端核對畫面指紋後代按按鍵，作答要帶這一頁的輸入權
// （[approvalBody]），失敗照回應的代碼分成幾種（[approvalFailure]）；「在终端里选」一律先交回。
import '../api/api.dart' show ApiError;
import '../api/models.dart' show ApprovalOption;
import '../cli/types.dart' show CliAdapter;

/// 卡片上的決定（web/src/connection.ts 的 ApprovalDecision）。
enum Decision { allow, allowSession, deny, answer, terminal }

/// 按下之後走哪一條路。
enum ApprovalRoute {
  /// 改到終端裡選（「在终端里选」「在终端里答」）：切到終端畫面；[ApprovalPlan.release] 時先交回 terminal，讓等著的 hook
  /// 放手（Codex 等 hook 回了才在終端問；它的提問也一樣）。
  terminal,

  /// 在終端裡替你選的提問（Codex）不回答：按中斷鍵停下這一輪，再交回 terminal 收起卡片。
  skipQuestion,

  /// 在終端裡替你選的提問（Codex）照卡片上的答案選：適配器的 `questions` 換算成每一題要選的，選完交回 terminal。要讀得到
  /// 那個會話的終端畫面（會話頁的 CLI 選單控制器），團隊頁做不到，改為進入會話回答。
  driveAnswers,

  /// 把決定交給等著的 hook（允许、本会话都允许、拒绝、拒绝并说明、Claude Code 的提問答案）；[ApprovalPlan.stopAfter] 時交回
  /// 之後按中斷鍵停下這一輪（hook 停不下來的 CLI：Codex 收到沒寫理由的拒絕會接著做）。
  handOver,
}

typedef ApprovalPlan = ({ApprovalRoute route, bool release, bool stopAfter});

/// 卡片上按下的決定（會話頁的等你卡片與團隊頁的審批卡共用）：`message` 是拒絕並說明的話，`answers` 是提問的回答（題目 →
/// 選的或寫的），`option` 是終端畫面審批上按的那一個原生選項（`ApprovalOption.index`），`persist` 是確認過要寫入設定文件。
typedef ApprovalDecide = void Function(
  Decision decision, {
  String? message,
  Map<String, Object>? answers,
  int? option,
  bool persist,
});

/// 照請求、CLI 的適配器與按下的決定排出要做的事。[drive] 是後端標的「回答時要替你在終端選」（`Approval.drive`），
/// [answered] 是提問交了答案（`answers` 不是 null）。
ApprovalPlan approvalPlan({
  required bool drive,
  required CliAdapter? cli,
  required Decision decision,
  String? message,
  bool answered = false,
  bool screen = false,
}) {
  // 在終端裡替你選的提問：卡片只是先把題目交來，怎麼選照適配器的 `questions`。
  if (drive && cli?.questions != null) {
    if (decision == Decision.terminal) return (route: ApprovalRoute.terminal, release: true, stopAfter: false);
    // 不回答：跟 Claude Code 一樣停下這一輪等你（在它的提問上按中斷鍵，答案都不送）。
    if (decision != Decision.answer || !answered) {
      return (route: ApprovalRoute.skipQuestion, release: false, stopAfter: false);
    }
    return (route: ApprovalRoute.driveAnswers, release: false, stopAfter: false);
  }
  if (decision == Decision.terminal) {
    // 終端畫面審批（[screen]）：後端看到卡片還在會繼續攔著，先交回 terminal 收起卡片，終端裡的面板留給你選。
    return (route: ApprovalRoute.terminal, release: screen || (cli?.releaseToTerminal ?? false), stopAfter: false);
  }
  final stop = decision == Decision.deny && (message?.trim() ?? '').isEmpty && (cli?.stopAfterDeny ?? false);
  return (route: ApprovalRoute.handOver, release: false, stopAfter: stop);
}

/// 終端畫面審批的原生選項按下時交回哪一個決定（照後端辨識的語意）：寫入設定文件的那一項也是允許，另外帶 `allowPersist`；
/// 認不出語意的選項是 null（卡片不提供，請在終端裡選）。
Decision? optionDecision(ApprovalOption option) => switch (option.role) {
  'allow' || 'persist' => Decision.allow,
  'allowSession' => Decision.allowSession,
  'deny' => Decision.deny,
  _ => null,
};

/// 作答的請求內容（`POST /sessions/{id}/approvals/{請求}`）。[control] 是這一頁的輸入權（會話頁是會話串流的，團隊頁是統籌
/// 會話的）：終端畫面審批要靠它核對誰在操作，沒有時後端回 `input_control_required`；經 hook 交來的請求不帶。
Map<String, Object> approvalBody({
  required Decision decision,
  String? message,
  Map<String, Object>? answers,
  int? option,
  bool persist = false,
  bool screen = false,
  ({String? page, String? ownerKey})? control,
}) => {
  'decision': decision.name,
  'message': ?message,
  'answers': ?answers,
  'optionIndex': ?option,
  if (persist) 'allowPersist': true,
  if (screen) 'page': ?control?.page,
  if (screen) 'ownerKey': ?control?.ownerKey,
};

/// 作答失敗的種類（照回應的 `code`，見後端 http.rs 的 `approve`）。
enum ApprovalFailureKind {
  /// 400 `invalid_request`：送的內容不對（例如多選同時勾了選項又寫了其他回答）；照原因顯示，可以改了再送。
  invalid,

  /// 409 `approval_already_handled`（與舊的後端沒有代碼的 409）：已經處理過了，卡片標成已處理。
  handled,

  /// 409 `approval_in_progress`：正在處理（別的裝置或剛才那一下），保持處理中，不再送。
  inProgress,

  /// 409 `approval_prompt_changed`：終端的提示已經變了，沒有按任何鍵；等新的卡片，不標成已處理。
  changed,

  /// 409 `approval_terminal_required`：無法確認，或已經按了一部分；要到終端裡看停在哪裡。
  terminal,

  /// 409 `input_control_required`：這一頁沒有輸入權（另一台在操作），或客戶端太舊沒有帶。
  inputControl,

  /// 409 `terminal_input_busy`：終端正在被直接操作，稍後重試。
  busy,

  /// 其他錯誤（連不上、會話不在運行…）。
  other,
}

typedef ApprovalFailure = ({ApprovalFailureKind kind, String message});

/// 把作答失敗分類，[message] 是可以直接顯示的簡體中文（後端的 `error`）。
ApprovalFailure approvalFailure(Object error) {
  if (error is! ApiError) return (kind: ApprovalFailureKind.other, message: error.toString());
  final kind = switch (error.code) {
    'invalid_request' => ApprovalFailureKind.invalid,
    'approval_already_handled' => ApprovalFailureKind.handled,
    'approval_in_progress' => ApprovalFailureKind.inProgress,
    'approval_prompt_changed' => ApprovalFailureKind.changed,
    'approval_terminal_required' => ApprovalFailureKind.terminal,
    'input_control_required' => ApprovalFailureKind.inputControl,
    'terminal_input_busy' => ApprovalFailureKind.busy,
    // 舊的後端：409 只有「已經處理過了」一種。
    null when error.status == 409 => ApprovalFailureKind.handled,
    _ => ApprovalFailureKind.other,
  };
  final fallback = switch (kind) {
    ApprovalFailureKind.handled => '这个请求已经处理过了（可能已在终端里选择）',
    ApprovalFailureKind.inProgress => '这个请求正在处理中，请勿重复操作',
    ApprovalFailureKind.changed => '终端里的提示已变化，请等待新的请求',
    ApprovalFailureKind.terminal => '无法确认操作结果，请在终端中处理',
    ApprovalFailureKind.inputControl => '请先在本设备取得输入权后重试',
    ApprovalFailureKind.busy => '终端正在操作，请稍后重试',
    _ => '提交失败',
  };
  return (kind: kind, message: error.message.trim().isEmpty ? fallback : error.message);
}

/// 卡片上的選項送出失敗的原因（照回應的 `code`，見後端 http.rs 的 `screen_input`）：後端有寫原因時照它，沒有時照代碼。
String screenInputFailure(Object error) {
  if (error is! ApiError) return error.toString();
  final fallback = switch (error.code) {
    'screen_changed' => '画面已变化，请重新选择',
    'screen_not_waiting' => '终端已不在等待操作',
    'input_control_required' => '请先在本设备取得输入权后重试',
    'approval_in_progress' => '正在处理卡片上的选择，请稍后重试',
    'terminal_input_busy' => '终端正在操作，请稍后重试',
    _ => '发送失败',
  };
  return error.message.trim().isEmpty ? fallback : error.message;
}

/// 等你的寬限（`CliState.waitGraceSince`）：agy 的確認狀態比終端面板早到（約 1.2 秒）、啟動時連發登入檢查
/// （約 3 秒），這段時間還沒有卡片，先不寫「终端里有选项在等你选择」，免得閃一下又換成卡片。狀態、角標與推送照舊。
/// 後端在寬限過了就不再帶這個欄位；這裡另外照本機時間最多擋 [limit]，推送斷了也不會一直不顯示。
class WaitGrace {
  static const limit = Duration(seconds: 3);

  int? _since;
  DateTime? _seen;

  /// 現在還要擋多久（不擋時是 null）：[since] 是這一次的 `waitGraceSince`，[now] 是本機時間。
  Duration? hold(int? since, DateTime now) {
    if (since == null) {
      _since = null;
      _seen = null;
      return null;
    }
    if (since != _since || _seen == null) {
      _since = since;
      _seen = now;
    }
    final left = limit - now.difference(_seen!);
    return left > Duration.zero ? left : null;
  }
}

final _omittedMiddle = RegExp(r'\s*…（已省略 \d+ [字行]）…\s*');

/// 判斷 [summary] 是否只是 [detail]（或其首行）本身／截短後的預覽，而非獨立的說明文字。
bool summaryPreviewsDetail(String summary, String detail) {
  if (summary.isEmpty) return true;
  if (detail == summary || detail.startsWith('$summary\n')) return true;
  if (summary.endsWith('…')) {
    final head = summary.substring(0, summary.length - 1);
    if (head.isEmpty || detail.startsWith(head)) return true;
  }
  final match = _omittedMiddle.firstMatch(summary);
  if (match != null) {
    final head = summary.substring(0, match.start);
    if (head.isNotEmpty && detail.startsWith(head)) return true;
  }
  return false;
}

/// 這個會話的權限確認與提問由執行內核負責：會話所在那台的 `/info` 宣告 `capabilities.screenApprovals`
/// 而且這個 CLI 走終端畫面審批（[CliAdapter.screenApprovals]），或會話快照帶 `cli.screenApprovals`（只在 CLI 狀態已知時
/// 才有，當補充）。這時頁面不再把這類面板接手成可以按的卡片（那條路沒有防偽、寫入設定的確認與 Ctrl+G 的提示）。欄位不在
/// 一律當成沒有：舊的執行內核照舊接手。經「服务器」連到的其他機器照那台自己的 `/info`。
bool screenApprovalsOwned({
  required Map<String, dynamic> capabilities,
  required CliAdapter? cli,
  required bool session,
}) => session || (capabilities['screenApprovals'] == true && (cli?.screenApprovals ?? false));
