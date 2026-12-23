// 「你离开的这段时间」（web/src/away.ts）：回到會話時，從這台裝置上次看到它之後的紀錄整理出跑了幾輪、改了哪些檔案、
// 測試過了沒、花了多少。全部從 CLI 的紀錄算，不叫 AI。上次看到的時刻存在 state/away_store.dart；交付證據
// （turn_result.dart）也用這裡的 isTestCommand、backgrounded。
import 'transcript.dart';

/// 離開多久才算「離開」（太短的切換不提示）。
const awayMs = 3 * 60000;

/// 常見的測試命令（npm test、vitest、cargo test、pytest、go test…）。
final _testCommand = RegExp(
  r'(^|[\s;&|(])((npm|pnpm|yarn|bun)\s+(run\s+)?test\b|(npx\s+|bunx\s+)?(vitest|jest|mocha|ava)\b|(npx\s+)?playwright\s+test\b|pytest\b|python3?\s+-m\s+(pytest|unittest)\b|cargo\s+(test|nextest)\b|go\s+test\b|rspec\b|phpunit\b|(mvn|gradle|\./gradlew)\s+(\S+\s+)*\S*test\b|make\s+(test|check)\b|deno\s+test\b|node\s+--test\b|ctest\b)',
);

bool isTestCommand(String command) => _testCommand.hasMatch(command);

final _background = RegExp('^Command running in background with ID');

/// 這一步的結果只是「放到後台跑了」（Claude Code 的 Bash 帶 run_in_background），不是跑完的結果：
/// 測試還沒有通過或沒通過（交付卡寫「测试没有跑完」）。
bool backgrounded(ResultEvent? result) => _background.hasMatch(result?.text ?? '');

/// Claude Code 背景命令的結束通知（task-notification 的摘要）：`Background command "<說明>" completed (exit code N)`
/// 或 `… failed with exit code N`。
final _backgroundEnd = RegExp(r'Background command "(.+?)" (?:completed \(exit code (\d+)|failed with exit code \d+)');

/// 放到背景跑的一步：結果記在哪（步驟的 key）、通知帶的工具呼叫 ID，與照名字對時用的說明（沒有時是命令）和摘要。
typedef _Background = ({String key, String id, String name, String summary});

/// 各項解析過的結果：一組步驟裡放到背景跑的、一則通知裡的背景命令結束。沒變的項目沿用同一個物件
/// （keepUnchangedFrom），所以每次重畫掃描整段只是走一遍清單。
final _backgroundsIn = Expando<List<_Background>>();
final _endsIn = Expando<List<({String name, bool ok})>>();

List<_Background> _backgroundsOf(StepsItem item) => _backgroundsIn[item] ??= [
  for (final step in item.steps)
    if (step is ToolStep && step.name == 'Bash' && backgrounded(step.result))
      (
        key: step.key,
        id: step.id,
        name: (step.description ?? '').isNotEmpty
            ? step.description!
            : (step.detail ?? '').isNotEmpty
            ? step.detail!
            : step.summary,
        summary: step.summary,
      ),
];

List<({String name, bool ok})> _endsOf(NoticeItem item) => _endsIn[item] ??= [
  for (final match in _backgroundEnd.allMatches(item.text)) (name: match.group(1)!, ok: match.group(2) == '0'),
];

/// 通知裡的名字是不是這一步：一樣，或這一步的說明、命令被後端截斷過（結尾「…」）時比開頭。
bool _named(_Background step, String name) {
  if (name == step.name || name == step.summary) return true;
  if (!step.name.endsWith('…') || step.name.length < 2) return false;
  return name.startsWith(step.name.substring(0, step.name.length - 1));
}

/// 整段對話裡放到背景跑的 Bash 步驟（照步驟的 key）→ 結束通知給的結果（結束碼 0 是成功）；還沒收到通知的不在裡面。
/// 結束通知可能在這一輪做完之後、甚至隔了別的提問才到，所以看整段。通知帶工具呼叫 ID 時照 ID 對；舊版後端沒有
/// ID，照說明（沒有時是命令）對還沒收到通知的最早一步。
Map<String, bool> backgroundEnds(List<Item> items) {
  final ends = <String, bool>{};
  final pending = <_Background>[];
  for (final item in items) {
    if (item is StepsItem) {
      pending.addAll(_backgroundsOf(item));
    } else if (item is NoticeItem && pending.isNotEmpty) {
      final tool = item.tool;
      for (final end in _endsOf(item)) {
        final at = tool != null
            ? pending.indexWhere((step) => step.id == tool)
            : pending.indexWhere((step) => _named(step, end.name));
        if (at >= 0) ends[pending.removeAt(at).key] = end.ok;
      }
    }
  }
  return ends;
}

/// 離開期間的摘要。[first] 是第一則新的提問（沒有就是第一個新項目）：點了捲到這裡。[files] 是改過的檔案（照第一次改的
/// 順序）；[tests] 是最後一次跑測試（[ok] 為 null 是還在跑）與一共跑了幾次。
class AwaySummary {
  const AwaySummary({
    required this.since,
    required this.turns,
    this.first,
    required this.files,
    this.tests,
    required this.cost,
  });

  final int since;
  final int turns;
  final String? first;
  final List<String> files;
  final ({bool? ok, String command, int runs})? tests;
  final double cost;
}

/// 從 [since] 之後的項目整理出摘要；什麼都沒發生時是 null。
AwaySummary? awaySummary(List<Item> items, int since) {
  var turns = 0;
  var spent = 0.0;
  String? first;
  String? firstAny;
  final files = <String>[];
  ({bool? ok, String command, int runs})? tests;
  Map<String, bool>? ends;
  for (final item in items) {
    // 步驟各自有時刻：整組早於 since，裡面也可能有之後才跑完的，下面一步一步看。
    if ((item.at == null || item.at! <= since) && item is! StepsItem) continue;
    if (item is! StepsItem) firstAny ??= item.key;
    switch (item) {
      case UserItem() || CommandItem():
        first ??= item.key;
      case TurnItem(:final cost):
        turns += 1;
        spent += cost ?? 0;
      case StepsItem(:final steps):
        for (final step in steps) {
          if (step is! ToolStep || step.at == null || step.at! <= since) continue;
          firstAny ??= item.key;
          final detail = step.detail;
          if (editTools.contains(step.name)) {
            final path = step.summary.split(' → ').last.trim();
            if (path.isNotEmpty && !files.contains(path)) files.add(path);
          } else if (step.name == 'Bash' &&
              isTestCommand(detail != null && detail.isNotEmpty ? detail : step.summary)) {
            final result = step.result;
            tests = (
              ok: result == null
                  ? null
                  : !backgrounded(result)
                  ? result.ok
                  : (ends ??= backgroundEnds(items))[step.key],
              command: step.summary,
              runs: (tests?.runs ?? 0) + 1,
            );
          }
        }
      default:
        break;
    }
  }
  if (turns == 0 && files.isEmpty && tests == null) return null;
  return AwaySummary(since: since, turns: turns, first: first ?? firstAny, files: files, tests: tests, cost: spent);
}

/// 離開了多久：「25 分钟」「2 小时 10 分」「3 天」。
String awayFor(int ms) {
  var minutes = (ms / 60000).round();
  if (minutes < 1) minutes = 1;
  if (minutes < 60) return '$minutes 分钟';
  final hours = minutes ~/ 60;
  if (hours < 24) return minutes % 60 != 0 ? '$hours 小时 ${minutes % 60} 分' : '$hours 小时';
  return '${hours ~/ 24} 天';
}
