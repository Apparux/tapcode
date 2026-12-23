// 輸入卡上方的工作小卡寫什麼（網頁端 web/src/Conversation.tsx 的 shownTool、shownThought、dockTool、dockThought、
// dockTasks，與 WorkDock 的 `running`）：這一輪最新的命令（還在跑的優先）、想好的下一步（Codex 思考的標題）、任務清單的
// 進度，以及整合收合為單行摘要列時的判斷與摘要組裝。測試在 test/logic/work_dock_test.dart。
import 'transcript.dart';

/// 小卡上的內容：[tool] 是這一輪最後一個命令（[running] 時還在跑，轉圈、寫跑了多久；跑完時圖示換成工具、字淡一點），
/// [thought] 是想好的下一步（有的時候寫它、不寫命令），[tasks] 是 CLI 現在這份計畫的任務（沒有時不列）。
typedef WorkDockData = ({ToolStep? tool, String? thought, bool running, List<Task> tasks});

/// 輸入卡上方「派出去的任务／顺便问／子代理」的計數摘要，供工作小卡收合為單行時合併呈現。
class WorkDockDispatchSummary {
  const WorkDockDispatchSummary({this.tasks = 0, this.asides = 0, this.subagents = 0, this.runningSubagents = 0});

  /// 派出去的任務數（不含顺便问）。
  final int tasks;

  /// 顺便问數量。
  final int asides;

  /// 可見子代理總數（含運行中與 15 秒短暫保留的已完成子代理）。
  final int subagents;

  /// 正在運行的子代理數。
  final int runningSubagents;

  bool get isEmpty => tasks == 0 && asides == 0 && subagents == 0;
  bool get isNotEmpty => !isEmpty;

  @override
  bool operator ==(Object other) =>
      other is WorkDockDispatchSummary &&
      other.tasks == tasks &&
      other.asides == asides &&
      other.subagents == subagents &&
      other.runningSubagents == runningSubagents;

  @override
  int get hashCode => Object.hash(tasks, asides, subagents, runningSubagents);
}

/// 單行摘要列右側的一顆濃縮計數徽章。
typedef WorkDockBadge = ({String text, bool done, bool accent});

/// 單行摘要列的文字、徽章與無障礙朗讀結果。
typedef WorkDockCollapsedSummary = ({String primaryText, List<WorkDockBadge> badges, String semanticsLabel});

/// 這一輪最後一個命令（還在跑的 [open] 優先）：從紀錄往前找到這一輪的提問為止。命令之間的空檔仍是上一個（小卡上淡一點），
/// 那一行不會一下有一下沒有；換下一輪就沒有。
ToolStep? shownTool(List<Item> items, ToolStep? open) {
  if (open != null) return open;
  for (var index = items.length - 1; index >= 0; index--) {
    final item = items[index];
    if (item is TurnItem || item is CommandItem) return null;
    if (item is UserItem && !insertedAt(items, index)) return null;
    if (item is! StepsItem) continue;
    for (var at = item.steps.length - 1; at >= 0; at--) {
      final step = item.steps[at];
      if (step is ToolStep) return step;
    }
  }
  return null;
}

/// 想好下一步、還沒動手（Codex 思考的標題）：這一輪最後一項是有標題的思考才算（通知、壓縮紀錄略過）；有命令在跑時照舊寫
/// 命令。
String? shownThought(List<Item> items, ToolStep? open) {
  if (open != null) return null;
  for (var index = items.length - 1; index >= 0; index--) {
    final item = items[index];
    if (item is NoticeItem || item is CompactItem) continue;
    return item is ThoughtItem ? item.title : null;
  }
  return null;
}

/// 小卡要不要出現、寫什麼：[live] 是這一輪還在進行（見 logic/steps.dart 的 chatLive），[pending] 是 CLI 在等你回應。
/// 命令與想好的下一步只在這一輪還在進行時寫；任務清單在還有沒走完的任務、或這一輪進行中而清單是這一輪動過的時列出
/// （全部走完、這一輪也結束了就收起，不再佔位置；之前那一輪走完的清單，下一輪工作時也不再列出）。[turnTasks] 是
/// 清單只在一輪裡有效的 CLI（見 CliAdapter.turnTasks）：那一輪收尾、或你送出下一則提問而清單沒再動過，沒走完的
/// 也收起。都沒有時是 null。
WorkDockData? workDockOf(Timeline timeline, {required bool live, required bool pending, bool turnTasks = false}) {
  final items = timeline.items;
  final open = timeline.open;
  final tool = live ? shownTool(items, open) : null;
  final rawThought = live ? shownThought(items, open) : null;
  // 網頁端照真假判斷（空字串的標題不算）。
  final thought = rawThought == null || rawThought.isEmpty ? null : rawThought;
  final tasks = planTasks(timeline);
  final stale = timeline.tasksStale;
  final listed =
      tasks.isNotEmpty && (tasks.every((task) => taskFinished(task.status)) ? live && !stale : !(turnTasks && stale));
  if (tool == null && thought == null && !listed) return null;
  return (tool: tool, thought: thought, running: open != null && !pending, tasks: listed ? tasks : const <Task>[]);
}

/// 工作小卡與下方分派小卡合計是否超過 1 列、具備收合為單行摘要列的條件。
bool canCollapseWorkDock(
  WorkDockData data, {
  WorkDockDispatchSummary? dispatch,
  bool toolExpanded = false,
  bool tasksExpanded = false,
}) {
  final hasStep = data.thought != null || data.tool != null;
  final hasTasks = data.tasks.isNotEmpty;
  final hasDispatch = dispatch != null && dispatch.isNotEmpty;
  return (hasStep && hasTasks) || hasDispatch || toolExpanded || tasksExpanded;
}

/// 組裝收合為單行摘要列時的文字、右側濃縮徽章與無障礙朗讀文字。
WorkDockCollapsedSummary summarizeWorkDock(WorkDockData data, {WorkDockDispatchSummary? dispatch}) {
  final thought = data.thought;
  final tool = data.tool;
  final tasks = data.tasks;
  final hasStep = thought != null || tool != null;
  final done = tasks.where((task) => task.status == 'completed').length;
  final current = tasks.where((task) => task.status == 'in_progress').firstOrNull;

  final String primaryText;
  if (thought != null) {
    primaryText = '${toolLabel('Thinking')} $thought';
  } else if (tool != null) {
    final description = tool.description;
    final body = description != null && description.isNotEmpty ? description : tool.summary;
    primaryText = '${toolLabel(tool.name)} $body';
  } else if (current != null) {
    primaryText = current.subject;
  } else if (tasks.isNotEmpty) {
    primaryText = '任务 $done/${tasks.length}';
  } else {
    primaryText = '';
  }

  final badges = <WorkDockBadge>[];
  if (tasks.isNotEmpty && (hasStep || current != null)) {
    final allDone = done == tasks.length;
    badges.add((text: '任务 $done/${tasks.length}', done: allDone, accent: !allDone));
  }
  if (dispatch != null && dispatch.isNotEmpty) {
    if (dispatch.subagents > 0) {
      final running = dispatch.runningSubagents.clamp(0, dispatch.subagents);
      final label = running > 0 && running < dispatch.subagents
          ? '子代理 $running/${dispatch.subagents}'
          : '子代理 ${dispatch.subagents}';
      badges.add((text: label, done: false, accent: running > 0));
    }
    if (dispatch.tasks > 0) {
      badges.add((text: '派工 ${dispatch.tasks}', done: false, accent: false));
    }
    if (dispatch.asides > 0) {
      badges.add((text: '顺便问 ${dispatch.asides}', done: false, accent: false));
    }
  }

  final parts = <String>[if (primaryText.isNotEmpty) primaryText, for (final badge in badges) badge.text];
  final summary = parts.join('，');
  final semanticsLabel = summary.isEmpty ? '工作详情已收起，点击展开' : '工作详情已收起：$summary，点击展开';
  return (primaryText: primaryText, badges: badges, semanticsLabel: semanticsLabel);
}
