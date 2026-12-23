// 結束後的恢復：交給 CLI 自己的恢復參數，有對上的對話 ID 就精確恢復那一段。對應 web/src/sessionActions.ts 的 recovery
// （LastSettings 在 lib/cli/session.dart）、forkPlan 與 forkName（順便問、收尾列的「从这里分叉」）與 resumeCommand
// （「管理会话」的恢復命令）；會話欄右鍵選單與「管理会话」做的事在 lib/state/session_ops.dart。
import '../api/models.dart';
import '../cli/index.dart';
import '../cli/session.dart' show LastSettings;
import 'title.dart' show displayTitle;

/// 結束後的恢復方式：按鈕上的字與新的執行的啟動參數。原本啟動時帶的參數照樣帶上，模型、審批模式、思考強度換成這段
/// 對話最後用的（在會話裡改過的，恢復後不會變回原本的）。思考強度用啟動參數（Claude Code 的 --effort 只管這次會話）。
({String label, List<String> args}) recovery(Session session, [LastSettings last = const LastSettings()]) {
  final label = (session.agentSessionId ?? '').isNotEmpty ? '恢复这段对话' : '继续最近的对话';
  final cli = cliOf(session.agent);
  if (cli == null) return (label: '重新打开终端', args: const []);
  return (label: label, args: cli.recoveryArgs(session.args, session.agentSessionId, last));
}

/// 分叉：從這段對話現在的樣子另開一段新的對話，原本的對話不動（Claude Code 的 --fork-session、Codex 的 fork 子命令，
/// 兩邊都另寫一份新的紀錄）。參數跟恢復一樣帶著原本的與最後用的模型、審批模式。沒有對上 CLI 的對話時不能分叉（null）。
List<String>? forkPlan(Session session, [LastSettings last = const LastSettings()]) {
  final cli = cliOf(session.agent);
  final conversation = session.agentSessionId ?? '';
  if (conversation.isEmpty || cli == null || !cli.supportsFork) return null;
  return cli.forkArgs(recovery(session, last).args, conversation);
}

/// 分叉出來的會話的名稱：原本的名稱後面標上「分叉」，會話欄裡分得出來（之後可以改名）；最長 100 個字（照 JS 的
/// slice，算 UTF-16 的長度）。
String forkName(Session session) {
  final name = '${displayTitle(session)} · 分叉';
  return name.length > 100 ? name.substring(0, 100) : name;
}

/// 在自己的終端裡接著這段對話的命令（有對上的對話 ID 才有；網頁端的 resumeCommand）：各 CLI 的恢復命令就是歷史對話
/// 清單上寫的那一段接上對話 ID（`claude --resume <ID>`、`codex resume <ID>`，跟網頁端適配器的 resumeCommand 一樣）。
String? resumeCommand(Session session) {
  final id = session.agentSessionId ?? '';
  final hint = cliOf(session.agent)?.resumeHint ?? '';
  return id.isEmpty || hint.isEmpty ? null : '$hint $id';
}
