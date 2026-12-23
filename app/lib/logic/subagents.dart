// 子代理：清單裡的一項、卡片上的名稱與狀態、跑了多久。搬自 web/src/subagents.ts 的 Subagent、AGENT_TOOLS、
// STATE_LABEL、agentTypeLabel、agentTitle、agentElapsed，與 web/src/Conversation.tsx 的 SubagentCard 裡
// 對不上子代理紀錄時的狀態（fallback）。Claude Code 的 Agent／Task 工具、Codex 的 spawn_agent 開出來的子代理
// 都有自己的紀錄，後端列出它們的狀態（事件連線的 `subagents`）。
import 'transcript.dart' show ToolStep, TranscriptEvent, buildTimeline, duration, toolLabel;
import 'work_dock.dart' show shownThought, shownTool;

/// 子代理的狀態：進行中、完成、中斷。
enum SubagentState { running, done, stopped }

/// 開子代理的工具。
const agentTools = {'Agent', 'Task'};

/// 狀態的寫法（STATE_LABEL）。
const subagentStateLabel = {SubagentState.running: '进行中', SubagentState.done: '完成', SubagentState.stopped: '中断'};

class Subagent {
  const Subagent({
    required this.id,
    this.toolUseId,
    required this.agentType,
    required this.description,
    this.background = false,
    this.startedAt,
    this.updatedAt,
    this.tools = 0,
    required this.state,
    this.nickname,
    this.cli,
  });

  factory Subagent.fromJson(Map<String, dynamic> json) => Subagent(
    id: json['id'] as String,
    toolUseId: json['toolUseId'] as String?,
    agentType: json['agentType'] as String? ?? '',
    description: json['description'] as String? ?? '',
    background: json['background'] == true,
    startedAt: (json['startedAt'] as num?)?.toInt(),
    updatedAt: (json['updatedAt'] as num?)?.toInt(),
    tools: (json['tools'] as num?)?.toInt() ?? 0,
    state: switch (json['state']) {
      'running' => SubagentState.running,
      'done' => SubagentState.done,
      _ => SubagentState.stopped,
    },
    nickname: json['nickname'] as String?,
    cli: json['cli'] as String?,
  );

  /// `agent-<id>.jsonl` 的 `<id>`。
  final String id;

  /// 主對話裡開這個子代理的工具呼叫（對話裡的卡片靠它對上）。
  final String? toolUseId;

  /// Explore、general-purpose、Plan…
  final String agentType;
  final String description;

  /// 在背景跑（主對話不等它）。
  final bool background;
  final int? startedAt;
  final int? updatedAt;

  /// 用了幾次工具。
  final int tools;
  final SubagentState state;

  /// Codex 給子代理取的名字（Heisenberg 之類）。
  final String? nickname;

  /// 哪一種 CLI 的子代理。
  final String? cli;
}

/// 子代理的類型名稱（general-purpose、default、self 這種一般用途的寫成「通用」）。
String agentTypeLabel(String type) => type == 'general-purpose' || type == 'default' || type == 'self' ? '通用' : type;

/// 卡片與清單上的名稱：Codex 有名字的寫「名字 · 類型」。
String agentTitle(Subagent agent) {
  final type = agentTypeLabel(agent.agentType);
  final nickname = agent.nickname;
  return nickname != null && nickname.isNotEmpty ? '$nickname · $type' : type;
}

/// 跑了多久（毫秒）：還在跑的算到現在，跑完的算到最後一次寫紀錄；不知道何時開始的是 0。
int agentElapsed(Subagent agent, int now) {
  final startedAt = agent.startedAt;
  if (startedAt == null || startedAt == 0) return 0;
  final end = agent.state == SubagentState.running ? now : (agent.updatedAt ?? startedAt);
  return end - startedAt < 0 ? 0 : end - startedAt;
}

/// 一項屬於哪一輪：已經收尾的、還沒收尾而對話還在進行的，或還沒收尾、對話已經停了的。
enum RoundState { done, ongoing, stopped }

/// 對不上子代理的紀錄時（舊的會話、後端還沒讀到）卡片的狀態：在背景跑的子代理，工具結果只說「開始跑了」
/// （Async agent launched），照這一輪算（已經收尾是完成，還在進行是進行中）；其餘照工具結果，沒有結果時看對話
/// 還在不在跑。
SubagentState fallbackState(ToolStep step, {required bool live, required RoundState round}) {
  final result = step.result;
  final text = result?.text ?? '';
  final launched = text.startsWith('Async agent launched') || text.startsWith('Created the following subagent:');
  if (launched) {
    return switch (round) {
      RoundState.done => SubagentState.done,
      RoundState.ongoing => SubagentState.running,
      RoundState.stopped => SubagentState.stopped,
    };
  }
  if (result != null) return result.ok ? SubagentState.done : SubagentState.stopped;
  return live ? SubagentState.running : SubagentState.stopped;
}

/// 跑完或中斷的子代理在輸入卡上方小卡短暫保留的時間，逾時後自動移除。
const subagentDoneLinger = Duration(seconds: 15);

/// 輸入卡上方小卡中子代理列的標題：優先顯示說明，沒有說明時退回類型／暱稱。
String subagentDockTitle(Subagent agent) {
  final description = agent.description.trim();
  return description.isNotEmpty ? description : agentTitle(agent);
}

/// 從子代理紀錄的事件清單中取出目前正在做（或最近一步）的摘要文字，沒有步驟或思考時回傳 null。
String? subagentActivityOf(List<dynamic> rawEvents) {
  if (rawEvents.isEmpty) return null;
  final events = <TranscriptEvent>[];
  for (final raw in rawEvents) {
    if (raw is Map) {
      final parsed = TranscriptEvent.fromJson(raw.cast<String, dynamic>());
      if (parsed != null) events.add(parsed);
    }
  }
  if (events.isEmpty) return null;
  final timeline = buildTimeline(events);
  final tool = shownTool(timeline.items, timeline.open);
  if (tool != null) {
    final label = toolLabel(tool.name);
    final detail = (tool.description != null && tool.description!.trim().isNotEmpty ? tool.description! : tool.summary)
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (detail.isEmpty) return label;
    // 工具說明本身已以相同動詞開頭（例如 Bash 說明「运行队列测试」），不重複拼接「运行」。
    if (detail == label || detail.startsWith(label)) return detail;
    return '$label $detail';
  }
  final thought = shownThought(timeline.items, timeline.open)?.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (thought != null && thought.isNotEmpty) return '思考 $thought';
  return null;
}

/// 輸入卡上方小卡中子代理列的第二行：正在做的事與已運行多久；跑完寫「已完成」、中斷寫「已中断」。
String subagentDockSubtitle(Subagent agent, {String? activity, required int now}) {
  final elapsed = agentElapsed(agent, now);
  final time = elapsed >= 1000 ? ' · ${duration(elapsed)}' : '';
  return switch (agent.state) {
    SubagentState.running => () {
      final doing = activity?.trim() ?? '';
      if (doing.isNotEmpty) return '$doing$time';
      final fallback = agent.tools > 0 ? '运行中 · ${agent.tools} 次工具' : '运行中';
      return '$fallback$time';
    }(),
    SubagentState.done => '已完成$time',
    SubagentState.stopped => '已中断$time',
  };
}

/// 追蹤輸入卡上方小卡要列出的子代理：
/// - 正在運行（含背景與經 SendMessage 接續後重新運行的）一律顯示；
/// - 從運行轉為完成或中斷的保留 [linger] 後自動移除；
/// - 首次看到就已完成的歷史子代理不顯示（仍可在右側欄「子代理」分頁查看）。
class DockSubagentsTracker {
  DockSubagentsTracker({this.linger = subagentDoneLinger});

  final Duration linger;

  /// 目前曾觀察到正在運行的子代理 ID。
  final _seenRunning = <String>{};

  /// 已結束但仍在保留視窗內的子代理（ID -> 轉為結束的時刻毫秒）。
  final _finishedAt = <String, int>{};

  /// 最近一次同步出的清單（正在運行在前，剛完成在後）。
  List<Subagent> _visible = const [];

  List<Subagent> get visible => _visible;

  bool get isNotEmpty => _visible.isNotEmpty;

  /// 依最新的 [all] 與目前時間 [now]（毫秒）同步可見子代理清單。
  List<Subagent> sync(List<Subagent> all, int now) {
    final lingerMs = linger.inMilliseconds;
    final present = <String>{};
    final running = <Subagent>[];
    final lingering = <(Subagent, int)>[];

    for (final agent in all) {
      present.add(agent.id);
      if (agent.state == SubagentState.running) {
        _seenRunning.add(agent.id);
        _finishedAt.remove(agent.id);
        running.add(agent);
        continue;
      }
      if (!_seenRunning.contains(agent.id)) continue;
      final finished = _finishedAt.putIfAbsent(agent.id, () => now);
      if (now - finished < lingerMs) {
        lingering.add((agent, finished));
      } else {
        _seenRunning.remove(agent.id);
        _finishedAt.remove(agent.id);
      }
    }

    // 從後端清單完全消失的子代理一併清掉。
    _seenRunning.removeWhere((id) => !present.contains(id));
    _finishedAt.removeWhere((id, _) => !present.contains(id));

    running.sort((a, b) => (a.startedAt ?? 0).compareTo(b.startedAt ?? 0));
    lingering.sort((a, b) => b.$2.compareTo(a.$2));

    _visible = List.unmodifiable([...running, for (final (agent, _) in lingering) agent]);
    return _visible;
  }

  /// 最近一個保留中子代理到期的剩餘時間；沒有保留中的項目時回傳 null。
  Duration? nextExpiry(int now) {
    if (_finishedAt.isEmpty) return null;
    final lingerMs = linger.inMilliseconds;
    int? earliest;
    for (final finished in _finishedAt.values) {
      final remain = lingerMs - (now - finished);
      if (earliest == null || remain < earliest) earliest = remain;
    }
    if (earliest == null) return null;
    return Duration(milliseconds: earliest <= 0 ? 0 : earliest);
  }

  void reset() {
    _seenRunning.clear();
    _finishedAt.clear();
    _visible = const [];
  }
}
