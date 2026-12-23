// 每一種 CLI 接到什麼程度（跟後端 agents/defs.rs 的 Kind 一樣）：有適配器的（Claude Code、Codex）、終端，在設定 →
// Agent 加進來的（Gemini CLI、OpenCode…或任意命令）都是「終端型」，照終端的方式開會話。
// 頁面各處照這裡判斷有沒有對話視圖、選項、排隊、恢復…，不比對 ID；加進來的 CLI 不必改程式。
// 對應 web/src/agentKinds.ts；有適配器的 CLI 清單對應 web/src/cli/index.ts 的 CLIS。
// 跟後端 /info 給的 CLI 清單有關的（rememberAgents、agentInfo、interruptKey）還沒搬。
// 有適配器的 CLI 清單在 lib/cli/index.dart。

import '../cli/index.dart';

export '../cli/index.dart' show clis, cliOf, CliAdapter;

/// 終端（登入用的 shell）的 ID。
const shellAgent = 'shell';

/// 會話記的是 CLI 的 ID：有適配器的照 ID，終端是 shell，其他的都是終端型。
String kindOf(String agent) {
  if (cliOf(agent) != null) return agent;
  return agent == shellAgent ? 'shell' : 'terminal';
}

/// 是不是終端本身（專案動作、會話旁的終端這類不另外開）。
bool isShell(String agent) => agent == shellAgent;

/// 讀得到 CLI 自己的對話紀錄：對話視圖、用量與花費、搜尋、主題、子代理、目標與匯出。
bool hasTranscript(String agent) => cliOf(agent) != null;

/// 看得出 CLI 在忙還是空著：排隊送出、插入當前回合、做完的提醒、同時做幾個方案。
bool tracksState(String agent) => hasTranscript(agent);

/// 只有已核對唯讀啟動參數的 CLI 才可作為交叉審查者。
bool canReview(String agent) => cliOf(agent)?.reviewArgs.isNotEmpty ?? false;

/// 排程只能選擇具備已核對啟動模式的 CLI，避免用空清單建立無法執行的任務。
bool canAutomate(String agent) => cliOf(agent)?.automationModes.isNotEmpty ?? false;

/// 接得回原來的對話：恢復、分叉、改了設定之後重新連接、接著最近的對話。
bool resumes(String agent) => hasTranscript(agent);

/// 照終端的方式用（終端與加進來的 CLI）：輸入卡把整段字送進去、沒有選項與對話視圖。
bool terminalLike(String agent) => !hasTranscript(agent);

/// CLI 的名稱（web/src/connection.ts 的 agentName；pages/session/composer.dart 另有一份只照適配器的 agentName）：有適配器的照它的名字，終端寫「终端」，加進來的照你取的（那台
/// /info 的 CLI 清單 [agents]），都沒有時用 ID。
String agentNameOf(String agent, [List<Map<String, dynamic>> agents = const []]) {
  final adapter = cliOf(agent);
  if (adapter != null) return adapter.name;
  if (isShell(agent)) return '终端';
  final name = agents.where((item) => item['id'] == agent).firstOrNull?['name'];
  return name is String && name.isNotEmpty ? name : agent;
}

/// 接好的 CLI 的名稱連成一串（web/src/cli/index.ts 的 cliNames）：「Claude Code 与 Codex」「Claude Code 或 Codex」。
String cliNames(String separator) => clis.map((cli) => cli.name).join(separator);
