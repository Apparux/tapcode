// 會話的狀態、會話欄第二行、時間與日期的寫法。對應 web/src/format.ts。
// 時間是毫秒；日期照這台裝置所在的時區（DateTime 的本地時間）。
import 'dart:math';

import 'package:clock/clock.dart' as clk;

import '../api/models.dart';
import 'agent_kinds.dart';
import 'queue_source.dart';
import 'seen.dart';
import 'tools.dart';

/// 清單用的相對時間；超過一週改顯示日期。日期一律換算為目前裝置所在的本地時區，不寫死固定時區。
String relativeTime(int at, int now) {
  final seconds = max(0, ((now - at) / 1000).round());
  if (seconds < 60) return '刚刚';
  final minutes = seconds ~/ 60;
  if (minutes < 60) return '$minutes分钟';
  final hours = minutes ~/ 60;
  if (hours < 24) return '$hours小时';
  final days = hours ~/ 24;
  if (days < 7) return '$days天';
  // 網頁端是 Intl.DateTimeFormat('zh-SG', { month: 'numeric', day: 'numeric' })：寫成「10-1」。
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  return '${date.month}-${date.day}';
}

enum SessionState { attention, flowing, running, exited, interrupted }

/// 只依據可觀察的事實：進程狀態、CLI 送出的提醒、最近是否有輸出。
SessionState sessionState(Session session, int now) {
  if (session.status == 'interrupted') return SessionState.interrupted;
  if (session.status != 'running') return SessionState.exited;
  if (needsYou(session)) return SessionState.attention;
  // 有 CLI 的狀態（Claude Code、Codex）時，閒著的 CLI 的輸出（照新尺寸重畫、打字的回顯）不算在
  // 輸出：剛進頁面、重新連線時不會寫「输出中」，看起來像在工作。
  final cli = session.cli;
  if (cli != null && cli.state != 'busy') return SessionState.running;
  final last = session.activity?.lastOutputAt;
  if (last != null && last != 0 && now - last < 2500) return SessionState.flowing;
  return SessionState.running;
}

/// 執行中的會話目前是否處於忙碌態（CLI 回報 busy、等待子代理／Workflow，或無 CLI 狀態且剛有輸出）：
/// 讓側欄與頁籤把「工作中」（品牌橘）與「靜默空閒運行中」（柔綠灰小點）在視覺上分開。
bool isSessionBusy(Session session, int now) {
  if (session.status != 'running' || needsYou(session)) return false;
  final cli = session.cli;
  if (cli != null) {
    return cli.state == 'busy' || waitingBackgroundAgents(cli);
  }
  final last = session.activity?.lastOutputAt;
  return last != null && last != 0 && now - last < 2500;
}

/// 對應網頁端的 STATE_LABELS。
const stateLabels = {
  SessionState.attention: '等你处理',
  SessionState.flowing: '输出中',
  SessionState.running: '运行中',
  SessionState.exited: '已结束',
  SessionState.interrupted: '已中断',
};

enum RowTone { attention, busy, done, idle }

/// 會話欄第二行：CLI 現在在做什麼。只有執行中的 Claude Code／Codex 才有，終端與已結束的會話只一行。
typedef RowStatus = ({RowTone tone, String text});

/// 停下來在等什麼：「等 2 个子代理」「等 1 个 Workflow」「等 2 个子代理、1 个 Workflow」；不知道幾個時「等子代理」。
String waitingFor([int? agents, int? workflows]) {
  final parts = [
    (agents ?? 0) != 0 ? '$agents 个子代理' : '',
    (workflows ?? 0) != 0 ? '$workflows 个 Workflow' : '',
  ].where((part) => part.isNotEmpty).toList();
  return parts.isNotEmpty ? '等 ${parts.join('、')}' : '等子代理';
}

String _elapsed(int ms) {
  final minutes = max(0, ms) ~/ 60000;
  if (minutes < 1) return '不到 1 分钟';
  if (minutes < 60) return '$minutes 分钟';
  final hours = minutes ~/ 60;
  final rest = minutes % 60;
  return rest != 0 ? '$hours 小时 $rest 分' : '$hours 小时';
}

// 只說「在等你」、沒有具體內容的通知文字，就只顯示「等你回应」。
final _generic = RegExp('waiting for your input|needs your attention', caseSensitive: false);

/// 只有值得注意的狀態才有第二行（工作中、等你、做完了沒看、有排隊）；看過的空閒會話只一行。
/// 置頂的會話離開了資料夾，第二行先寫專案名。
RowStatus? rowStatus(Session session, int now, bool unread, [String? project]) {
  final status = _activity(session, now, unread);
  if (project == null || project.isEmpty) return status;
  return status != null ? (tone: status.tone, text: '$project · ${status.text}') : (tone: RowTone.idle, text: project);
}

/// 對話紀錄裡最新的一步怎麼寫：工具寫「运行 npm test」「编辑 src/App.tsx」，說的話寫第一行。
String stepText(SessionStep step) {
  final tool = step.tool;
  if (tool == null || tool.isEmpty) return step.text;
  final label = toolLabel(tool);
  return step.text.isNotEmpty ? '$label ${step.text}' : label;
}

/// 等你在頁面上決定的事由：提問寫題目，其他寫要你批准哪一步。
String _approvalReason(Approval approval) {
  final question = approval.questions.firstOrNull;
  if (question == null) return stepText(SessionStep(tool: approval.tool, text: approval.summary));
  final header = question.header;
  return header != null && header.isNotEmpty ? header : question.question;
}

String _approvalText(Approval approval) =>
    '${approval.questions.isNotEmpty ? '等你回答' : '等你批准'} · ${_approvalReason(approval)}';

/// CLI 送出的提醒裡寫的事（只寫「在等你輸入」這類通用說法的不算）。
String? _attentionDetail(Attention attention) => [
  attention.message,
  attention.title,
].where((text) => text != null && text.isNotEmpty && !_generic.hasMatch(text)).firstOrNull;

/// CLI 啟動時停在哪一種確認。
String? _promptReason(String? prompt) => switch (prompt) {
  'trust' => '确认信任这个文件夹',
  'hooks' => '确认信任新的 hook',
  'choice' => '启动时的选择',
  _ => null,
};

/// 會話在等你處理的事由，不帶「等你批准」這類前綴（給自己有「待你处理」標記的清單用）；沒在等你，或看不出事由時是 null。
/// 判斷的先後與 [rowStatus] 的第二行相同。
String? waitingReason(Session session) {
  if (!needsYou(session)) return null;
  final approval = session.approval;
  if (approval != null) return _approvalReason(approval);
  final attention = session.activity?.attention;
  return (attention == null ? null : _attentionDetail(attention)) ?? _promptReason(session.cli?.prompt);
}

RowStatus? _activity(Session session, int now, bool unread) {
  // 終端與加進來的 CLI 看不出在做什麼，只有一行。
  if (session.status != 'running' || terminalLike(session.agent)) return null;
  // CLI 經 hook 交來的權限請求、提問：寫要你批准的那一步。
  final approval = session.approval;
  if (approval != null) return (tone: RowTone.attention, text: _approvalText(approval));
  // 發送失敗的不算排隊（不會自己送出），另外提醒：要你重發或刪掉。「排队」只算使用者打的；Tap-Code 自動送的團隊通知、
  // 派工另寫「团队通知待送达 N 条」。
  final pending = [
    for (final item in session.queue)
      if (item.state != 'failed') item,
  ];
  final waiting = userQueue(pending).length;
  final teamWaiting = teamQueue(pending);
  final failedItems = [
    for (final item in session.queue)
      if (item.state == 'failed') item,
  ];
  final failedUser = userQueue(failedItems).length;
  final failedTeam = teamQueue(failedItems);
  final queued = [
    if (waiting != 0) '排队 $waiting 条',
    if (teamWaiting.isNotEmpty) teamPendingText(teamWaiting),
  ].join(' · ');
  final failed = [
    if (failedUser != 0) '$failedUser 条消息发送失败',
    if (failedTeam.isNotEmpty) '${teamCounts(failedTeam)}发送失败',
  ].join(' · ');
  // CLI 送出的提醒（寫的是要你做什麼）；沒有提醒、CLI 自己說在等你的在下面。
  final attention = session.activity?.attention;
  if (attention != null && needsYou(session)) {
    final detail = _attentionDetail(attention);
    return (tone: RowTone.attention, text: detail != null ? '等你 · $detail' : '等你回应');
  }
  final cli = session.cli;
  if (cli != null && cli.state == 'waiting') {
    final reason = _promptReason(cli.prompt);
    return (tone: RowTone.attention, text: reason != null ? '等你 · $reason' : '等你回应');
  }
  if (failed.isNotEmpty) return (tone: RowTone.attention, text: failed);
  // 用時是這一段工作一共做了多久（中間等子代理、等你確認、排著的下一則開了新的一輪、它自己接著做
  // 都不從頭算），你再送新的話才重新算。
  final working = cli != null ? (cli.workingSince ?? cli.since) : 0;
  // 工作中：寫對話紀錄裡最新的一步（正在跑的命令、在改的檔案、剛說的話），還沒動作時寫「工作中」。
  if (cli != null && cli.state == 'busy') {
    // 正在重新連線模型服務：寫第幾次，說明灰（不是在做事，也不是在等你）。
    final retry = retryText(cli);
    if (retry != null) {
      return (tone: RowTone.idle, text: '$retry · ${_elapsed(now - working)}${queued.isNotEmpty ? ' · $queued' : ''}');
    }
    final step = cli.step;
    return (
      tone: RowTone.busy,
      text:
          '${step != null ? stepText(step) : '工作中'} · ${_elapsed(now - working)}${queued.isNotEmpty ? ' · $queued' : ''}',
    );
  }
  // 這一輪先停下來等子代理：還沒做完（它們回報時接著做），不寫「完成了」。
  if (waitingBackgroundAgents(cli)) {
    return (
      tone: RowTone.busy,
      text:
          '${waitingFor(cli!.agents, cli.workflows)} · ${_elapsed(now - working)}${queued.isNotEmpty ? ' · $queued' : ''}',
    );
  }
  // 做完了：寫這一段一共做了多久（有新回复由列上的圓點表示）。「用时 5 分钟」「用时不到 1 分钟」。
  if (unread) {
    // 最後說的話的第一行：不點進去也看得出它做了什麼、結論是什麼。
    final step = cli?.step;
    if (step != null && (step.tool ?? '').isEmpty) return (tone: RowTone.done, text: '完成了 · ${step.text}');
    final workedMs = cli?.workedMs;
    if (workedMs == null) return (tone: RowTone.done, text: '完成了，有新回复');
    final took = _elapsed(workedMs);
    return (tone: RowTone.done, text: '完成了 · 用时${RegExp(r'^\d').hasMatch(took) ? ' ' : ''}$took');
  }
  if (queued.isNotEmpty) return (tone: RowTone.idle, text: queued);
  // 做完了，只剩背景命令（開著的開發伺服器之類）：提一句是哪一個，免得忘了它還在跑。
  final tasks = cli?.tasks ?? const <BackgroundTask>[];
  return (cli?.shells ?? false) || tasks.isNotEmpty ? (tone: RowTone.idle, text: backgroundText(tasks)) : null;
}

/// CLI 正在重新連線模型服務時的狀態文字：「正在重新连接（第 2/5 次）」；次數或上限缺一個時只寫「正在重新连接」。
/// 沒在重試（或不是工作中）時是 null。
String? retryText(CliState? cli) {
  final retry = cli?.reconnecting;
  if (retry == null || cli!.state != 'busy') return null;
  final attempt = retry.attempt;
  final max = retry.max;
  if (attempt == null || max == null || attempt > max) return '正在重新连接';
  return '正在重新连接（第 $attempt/$max 次）';
}

/// 模型已閒置、只剩後台命令在跑（舊後端報 `idle`，新後端報 `background` 且無待回子代理與 Workflow）。
bool onlyBackgroundShells(CliState? cli) =>
    cli != null &&
    (cli.shells || cli.tasks.isNotEmpty) &&
    (cli.state == 'idle' || (cli.state == 'background' && (cli.agents ?? 0) == 0 && (cli.workflows ?? 0) == 0));

/// 這一輪先停下來等背景子代理或 Workflow 回報。
bool waitingBackgroundAgents(CliState? cli) => cli != null && cli.state == 'background' && !onlyBackgroundShells(cli);

/// 背景命令怎麼稱呼：CLI 寫的說明，沒有時是命令。
String taskLabel(BackgroundTask task) {
  final description = task.description;
  return description != null && description.isNotEmpty ? description : task.command;
}

/// 只剩背景命令在跑時怎麼寫（會話欄第二行、工作膠囊）：「后台在跑 · 开发服务器」「… 等 2 个」。
String backgroundText(List<BackgroundTask> tasks) {
  if (tasks.isEmpty) return '后台命令还在跑';
  final more = tasks.length > 1 ? ' 等 ${tasks.length} 个' : '';
  return '后台在跑 · ${taskLabel(tasks[0])}$more';
}

String statusText(Session session, int now) {
  final state = sessionState(session, now);
  final exitCode = session.exitCode;
  if (state == SessionState.exited && exitCode != null) return '已结束 · 退出码 $exitCode';
  final last = session.activity?.lastOutputAt;
  if (state == SessionState.running && last != null && last != 0) {
    final ago = relativeTime(last, now);
    if (ago == '刚刚') return '运行中 · 刚刚有输出';
    return RegExp(r'^\d+-\d+$').hasMatch(ago) ? '运行中 · 最后输出于 $ago' : '运行中 · $ago前有输出';
  }
  return stateLabels[state]!;
}

/// 某個時刻：今天只寫時刻，其他日子加上月/日。`now` 是現在（省略時是這一刻；網頁端沒有這個參數，照 new Date() 比）。
String clock(int at, [int? now]) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  final today = now != null ? DateTime.fromMillisecondsSinceEpoch(now) : clk.clock.now();
  final time = hourMinute(at);
  return date.year == today.year && date.month == today.month && date.day == today.day
      ? time
      : '${date.month}/${date.day} $time';
}

/// 某個時刻的「時:分」（24 小時制）。
String hourMinute(int at) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  return '${'${date.hour}'.padLeft(2, '0')}:${'${date.minute}'.padLeft(2, '0')}';
}

/// 對應網頁端的 WEEKDAYS（照 JS 的 getDay()：週日是 0）。
const weekdays = ['周日', '周一', '周二', '周三', '周四', '周五', '周六'];

/// 按日期分組的標題：今天、昨天，今年的寫「10月17日 周五」，更早的加上年份。比現在還晚一點的
/// （兩台機器的時鐘差一點）也算今天。`now` 省略時是這一刻。
String dayLabel(int at, [int? now]) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  final current = now != null ? DateTime.fromMillisecondsSinceEpoch(now) : clk.clock.now();
  final today = DateTime(current.year, current.month, current.day);
  final day = DateTime(date.year, date.month, date.day);
  final days = ((today.millisecondsSinceEpoch - day.millisecondsSinceEpoch) / 86_400_000).round();
  if (days <= 0) return '今天';
  if (days == 1) return '昨天';
  // DateTime.weekday 的週日是 7，換成 getDay() 的 0。
  final text = '${date.month}月${date.day}日 ${weekdays[date.weekday % 7]}';
  return date.year == today.year ? text : '${date.year}年$text';
}
