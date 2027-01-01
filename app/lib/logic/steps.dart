// 對話裡步驟清單的幾條規則：這一輪還在不在進行、哪一組命令是最新的、命令組展開了沒有、收著時後面寫什麼。
// 對應 web/src/Conversation.tsx 的 Conversation（`live`）、Steps（`latest` 怎麼給）與 CommandGroup（`open`、
// `described`）；網頁端寫在元件裡，沒有 vitest 案例，測試在 test/logic/steps_test.dart。
import 'dart:math' as math;

import 'transcript.dart';

/// 這一輪還在進行（網頁端 Conversation 的 `live`）：會話在跑，CLI 在工作、先停下來等子代理（[waiting]，CLI 的狀態是
/// background）或紀錄裡有還沒結果的工具（[open]，CLI 正在執行它），而且不是在等你回應（[pending]）。最後一輪的過程不收起、
/// 最後一段步驟裡還沒結果的工具轉圈、最新的一組命令展開、工作中的膠囊、不補最後一輪的收尾列，都照它。
bool chatLive({
  required bool running,
  required bool working,
  required bool open,
  required bool pending,
  bool waiting = false,
}) => running && (working || waiting || open) && !pending;

/// 是不是最新的一組命令（網頁端 CommandGroup 的 `latest`）：[live] 是這段步驟還在進行（這一輪還在進行，見 [chatLive]，
/// 而且這段步驟是對話的最後一項），這一組又是這段步驟的最後一列（正在跑，或剛跑完、下一步還沒來）。
bool latestCommands({required bool live, required int index, required int count}) => live && index == count - 1;

/// 命令組展開了沒有：點過的照你點的（[kept]，展開、收起都記著）；沒點過的，最新的一組展開，這一輪往下做了別的、做完了
/// 就收起。搜尋到裡面的字時（[hit]）照樣展開。
bool commandsOpen({required bool? kept, required bool latest, bool hit = false}) => (kept ?? latest) || hit;

/// 收著的「运行了 N 条命令」後面寫的（網頁端的 `described`，用「、」接起來）：每一條 CLI 自己寫的說明，照順序，同一句
/// 只寫一次（Codex 好幾條命令常共用一個思考標題）；沒寫說明的不算。
List<String> describedCommands(List<ToolStep> steps) => [
  ...{
    for (final step in steps)
      if (step.description case final text? when text.isNotEmpty) text,
  },
];

/// 一組工具步驟的高密度統計摘要：用於收起的「工作了 X」與「N 个步骤」列，不用展開即可掌握讀寫改動與執行狀態。
typedef StepSummary = ({int total, int running, int failed, int added, int removed, String actions});

/// 單一步驟的執行耗時（毫秒）；還在跑或紀錄未帶起訖時間時是 null。
int? stepDurationMs(ToolStep step) {
  final start = step.at;
  final end = step.result?.at;
  if (start == null || end == null || end <= start) return null;
  return end - start;
}

/// 彙整一組工具步驟的動作分佈、編輯增刪行數、進行中與失敗次數。動作照固定的順序（读、搜、改、运行、子代理、其他）全部
/// 列出：每一輪的同一類都在差不多的位置，往下掃的時候比得出哪一輪改了東西、哪一輪只是讀。
StepSummary summarizeSteps(Iterable<ToolStep> steps, {bool live = false}) {
  var total = 0;
  var running = 0;
  var failed = 0;
  var added = 0;
  var removed = 0;
  var reads = 0;
  var edits = 0;
  var searches = 0;
  var runs = 0;
  var agents = 0;
  var others = 0;
  for (final step in steps) {
    total++;
    final result = step.result;
    if (result == null) {
      if (live) running++;
    } else if (!result.ok) {
      failed++;
    } else if (editTools.contains(step.name)) {
      added += result.added ?? 0;
      removed += result.removed ?? 0;
    }
    switch (step.name) {
      case 'Read':
        reads++;
      case 'Edit' || 'MultiEdit' || 'Write' || 'NotebookEdit':
        edits++;
      case 'Grep' || 'Glob' || 'WebSearch' || 'WebFetch':
        searches++;
      case 'Bash' || 'BashOutput':
        runs++;
      case 'Agent' || 'Task':
        agents++;
      default:
        others++;
    }
  }
  final parts = <String>[
    if (reads > 0) '读 $reads',
    if (searches > 0) '搜 $searches',
    if (edits > 0) '改 $edits',
    if (runs > 0) '运行 $runs',
    if (agents > 0) '子代理 $agents',
    if (others > 0) '其他 $others',
  ];
  return (
    total: total,
    running: running,
    failed: failed,
    added: added,
    removed: removed,
    actions: parts.join('\u3000'),
  );
}

/// 彙整一段被收起的工作過程（[WorkFold] 覆蓋的所有時間軸項目）裡全部工具步驟。
StepSummary summarizeFoldItems(Iterable<Item> items) => summarizeSteps([
  for (final item in items)
    if (item is StepsItem) ...item.steps.whereType<ToolStep>(),
]);

/// 電腦與手機自動展開步驟時最多直接列出的最近列數。
const desktopAutoStepRows = 8;
const mobileAutoStepRows = 5;

/// 目前進行中那一輪的範圍與最新一段步驟的位置；未在進行中時 [roundKey] 為 null、[activeStepsIndex] 為 -1。
typedef OngoingStepsRound = ({String? roundKey, int roundStart, int activeStepsIndex});

/// 找出目前進行中那一輪的起始索引、識別鍵，以及這一輪內最新一段 [StepsItem] 的索引。
/// 步驟之間夾著說明文字、思考或中途插入的訊息時，[activeStepsIndex] 仍指向前一段步驟，直到下一段步驟出現才切換。
OngoingStepsRound ongoingStepsRound(List<Item> items, {required bool live}) {
  if (!live || items.isEmpty) {
    return (roundKey: null, roundStart: items.length, activeStepsIndex: -1);
  }
  var roundStart = 0;
  var roundKey = 'head';
  for (var index = items.length - 1; index >= 0; index--) {
    final item = items[index];
    if (item is TurnItem) {
      roundStart = index + 1;
      roundKey = 'after:${item.key}';
      break;
    }
    if (item is CommandItem || (item is UserItem && !insertedAt(items, index))) {
      roundStart = index;
      roundKey = 'turn:${item.key}';
      break;
    }
  }
  var activeStepsIndex = -1;
  for (var index = items.length - 1; index >= roundStart; index--) {
    if (items[index] is StepsItem) {
      activeStepsIndex = index;
      break;
    }
  }
  return (roundKey: roundKey, roundStart: roundStart, activeStepsIndex: activeStepsIndex);
}

/// 自動展開步驟時實際顯示的一項（[index] 為原 [entries] 中的位置；命令組若僅截取末尾幾條命令，放在 [shownSteps]）。
typedef VisibleStepEntry = ({int index, StepEntry entry, List<ToolStep>? shownSteps});

/// 自動展開步驟的列數裁切結果：[hiddenSteps] 為收進頂端「前面 N 步」的步驟數（0 代表未超出上限）。
typedef StepRowsSlice = ({int hiddenSteps, List<VisibleStepEntry> entries});

/// 依 [maxRows] 由新到舊保留最近的步驟列；展開中的命令組按組內命令逐條計入列數，超出部分收進 [hiddenSteps]。
/// 思考列不算步驟：隱藏的思考不計入 [hiddenSteps]，且自動展開時列數優先留給步驟（步驟填不滿時空出的列數給思考，否則
/// 思考最多佔用四分之一、至少 1 列），避免整個畫面都被思考填滿。[maxRows] 為 null 時不限制列數，完整列出全部項目。
StepRowsSlice sliceStepEntries(
  List<StepEntry> entries, {
  required int? maxRows,
  required bool Function(int index, CommandGroup group) isGroupOpen,
}) {
  if (maxRows == null || entries.isEmpty) {
    return (
      hiddenSteps: 0,
      entries: [for (final (index, entry) in entries.indexed) (index: index, entry: entry, shownSteps: null)],
    );
  }
  var toolRows = 0;
  var thoughtRows = 0;
  for (final (index, entry) in entries.indexed) {
    switch (entry) {
      case SingleStep(:final step):
        step is ThinkingStep ? thoughtRows++ : toolRows++;
      case CommandGroup(:final steps):
        toolRows += isGroupOpen(index, entry) ? steps.length : 1;
    }
  }
  if (toolRows + thoughtRows <= maxRows) {
    return (
      hiddenSteps: 0,
      entries: [for (final (index, entry) in entries.indexed) (index: index, entry: entry, shownSteps: null)],
    );
  }
  var remaining = maxRows;
  var thoughtRemaining = math.max(math.max(1, maxRows ~/ 4), maxRows - toolRows);
  var hiddenSteps = 0;
  var hiddenThoughts = 0;
  final reversed = <VisibleStepEntry>[];
  for (var index = entries.length - 1; index >= 0; index--) {
    final entry = entries[index];
    switch (entry) {
      case SingleStep(:final step):
        if (step is ThinkingStep) {
          if (remaining > 0 && thoughtRemaining > 0) {
            remaining--;
            thoughtRemaining--;
            reversed.add((index: index, entry: entry, shownSteps: null));
          } else {
            hiddenThoughts++;
          }
        } else if (remaining > 0) {
          remaining--;
          reversed.add((index: index, entry: entry, shownSteps: null));
        } else {
          hiddenSteps++;
        }
      case CommandGroup(:final steps):
        if (remaining <= 0) {
          hiddenSteps += steps.length;
          continue;
        }
        if (!isGroupOpen(index, entry)) {
          remaining--;
          reversed.add((index: index, entry: entry, shownSteps: null));
          continue;
        }
        if (steps.length <= remaining) {
          remaining -= steps.length;
          reversed.add((index: index, entry: entry, shownSteps: null));
        } else {
          final cut = steps.length - remaining;
          hiddenSteps += cut;
          remaining = 0;
          reversed.add((index: index, entry: entry, shownSteps: steps.sublist(cut)));
        }
    }
  }
  final visible = reversed.reversed.toList();
  // 若步驟本身剛好塞進上限、但較早的思考因讓位而被收起，將最早的一項步驟一併收進「前面 N 步」，確保點擊即可展開全部記錄。
  if (hiddenSteps == 0 && hiddenThoughts > 0) {
    final oldestToolAt = visible.indexWhere(
      (item) => item.entry is! SingleStep || (item.entry as SingleStep).step is ToolStep,
    );
    if (oldestToolAt >= 0) {
      final oldest = visible[oldestToolAt];
      switch (oldest.entry) {
        case SingleStep():
          visible.removeAt(oldestToolAt);
          hiddenSteps = 1;
        case CommandGroup(:final steps):
          final currentShown = oldest.shownSteps ?? steps;
          if (isGroupOpen(oldest.index, oldest.entry as CommandGroup) && currentShown.length > 1) {
            visible[oldestToolAt] = (index: oldest.index, entry: oldest.entry, shownSteps: currentShown.sublist(1));
            hiddenSteps = 1;
          } else {
            visible.removeAt(oldestToolAt);
            hiddenSteps = currentShown.length;
          }
      }
    }
  }
  return (hiddenSteps: hiddenSteps, entries: visible);
}

/// 命令組內附帶的讀檔與搜尋統計（標題後以說明灰補寫，例如「读 1」「读 1　搜 1」）。
String commandGroupExtraStats(Iterable<ToolStep> steps) {
  var reads = 0;
  var searches = 0;
  for (final step in steps) {
    switch (step.name) {
      case 'Read':
        reads++;
      case 'Grep' || 'Glob' || 'WebSearch' || 'WebFetch':
        searches++;
    }
  }
  return [if (reads > 0) '读 $reads', if (searches > 0) '搜 $searches'].join('\u3000');
}

/// 一步都沒有的過程寫什麼：想了幾次、說了幾段（「思考 2　说明 1」）。有步驟、或兩樣都沒有時是空的。
String quietFoldSummary(Iterable<Item> items) {
  var thoughts = 0;
  var notes = 0;
  for (final item in items) {
    if (item is StepsItem && item.steps.any((step) => step is ToolStep)) return '';
    if (item is ThoughtItem) thoughts++;
    if (item is StepsItem) thoughts += item.steps.whereType<ThinkingStep>().length;
    if (item is AssistantItem) notes++;
  }
  return [if (thoughts > 0) '思考 $thoughts', if (notes > 0) '说明 $notes'].join('\u3000');
}
