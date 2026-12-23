// 會話的目標（參考 Codex Remote 的 Goal：計畫解決怎麼做，目標解決做到什麼程度才算完成）：一句話加幾條完成條件，
// 你打勾才算完成，Tap-Code 不自己判斷。搬自 web/src/review.ts（planGoal、goalProgress、goalPrompt 與 reviewApi 的
// 路徑）；資料模型（Goal、GoalCondition）在 api/models.dart，隨會話快照推送。測試在 test/logic/review_test.dart（搬自
// web/src/review.test.ts）。
import '../api/models.dart' show Goal, GoalCondition;
import 'transcript.dart' show Timeline, planTasks, taskFinished;

/// 目標的字最多幾個、每條完成條件最多幾個字、最多幾條（Goal.tsx 的 maxLength 與 12）。
const goalChars = 300;
const conditionChars = 200;
const conditionLimit = 12;

/// 改目標時送出去的（`PUT /sessions/{id}/goal`）：條件帶著原本的 id（勾過的留著勾），新加的不帶。
typedef GoalDraft = ({String text, List<({String? id, String text})> conditions});

/// 送出去的 JSON（GoalDraft 照網頁端的寫法：新加的條件沒有 id 這個鍵）。
Map<String, Object?> goalBody(GoalDraft draft) => {
  'text': draft.text,
  'conditions': [
    for (final condition in draft.conditions) {if (condition.id != null) 'id': condition.id, 'text': condition.text},
  ],
};

/// 接口的路徑（reviewApi）：設定與清除目標、勾一條完成條件。
String goalPath(String session) => '/sessions/${Uri.encodeComponent(session)}/goal';
String conditionPath(String session, String condition) =>
    '${goalPath(session)}/conditions/${Uri.encodeComponent(condition)}';

/// 沒有手動目標時的自動目標：CLI 自己的任務清單（Claude Code 的待辦、Codex 的計畫）就是完成條件，CLI 做完一項就自動
/// 打勾；目標寫這份清單開始的那一輪提問（沒有時用對話標題）。不另外問 AI。沒有任務清單時沒有。
Goal? planGoal(Timeline timeline) {
  final tasks = planTasks(timeline).where((task) => task.subject.trim().isNotEmpty).toList();
  if (tasks.isEmpty) return null;
  final plan = timeline.plan?.text ?? '';
  final title = timeline.title ?? '';
  return Goal(
    text: plan.isNotEmpty
        ? plan
        : title.isNotEmpty
        ? title
        : '这一轮的计划',
    conditions: [
      for (final task in tasks)
        GoalCondition(id: task.id, text: task.subject.trim(), done: task.status == 'completed', state: task.status),
    ],
  );
}

/// 對話頂部常駐列用的自動目標：所有任務均已走完（做完，或 agy 標成跳過、失敗）後自動收起，不再常駐佔據對話上方
/// 空間；仍有待辦或進行中任務時照常顯示。[turnTasks] 是清單只在一輪裡有效的 CLI（見 CliAdapter.turnTasks）：清單是
/// 之前那一輪留下的時也收起。手動設定的目標不受影響。
Goal? activePlanGoal(Timeline timeline, {bool turnTasks = false}) {
  if (turnTasks && timeline.tasksStale) return null;
  final goal = planGoal(timeline);
  if (goal == null) return null;
  if (goal.conditions.isNotEmpty && goal.conditions.every((item) => item.done || taskFinished(item.state ?? ''))) {
    return null;
  }
  return goal;
}

/// 勾了幾條、一共幾條。
({int done, int total}) goalProgress(Goal goal) =>
    (done: goal.conditions.where((condition) => condition.done).length, total: goal.conditions.length);

/// 把目標寫成一段給 CLI 的話（放進輸入卡，你看過再送）。
String goalPrompt(Goal goal) {
  final lines = ['目标：${goal.text}'];
  if (goal.conditions.isNotEmpty) {
    lines.add('完成条件：');
    for (final (index, condition) in goal.conditions.indexed) {
      lines.add('${index + 1}. ${condition.text}${condition.done ? '（已确认）' : ''}');
    }
  }
  lines.add('请围绕这个目标工作。做完后逐条说明每个完成条件是怎么验证的（跑了什么命令、结果如何）；没有验证过的写“未验证”。');
  return lines.join('\n');
}

/// 「放进输入框」之後的草稿（SessionView.tsx 的 sendGoal）：草稿是空的就換成目標的那段話；有草稿時接在後面（輸入卡的
/// append：不是空白結尾的先補一個空格，換一行再接，最後補一個空格）。
String withGoal(String draft, Goal goal) {
  final text = goalPrompt(goal);
  if (draft.trim().isEmpty) return text;
  final glue = RegExp(r'\s$').hasMatch(draft) ? '' : ' ';
  return '$draft$glue\n$text ';
}

/// 自動目標裡一項的狀態怎麼念（Goal.tsx 的 STATE_LABEL，沒有的是「未开始」）。
String conditionStateLabel(GoalCondition condition) => switch (condition.done ? 'completed' : (condition.state ?? '')) {
  'completed' => '已完成',
  'in_progress' => '进行中',
  'skipped' => '已跳过',
  'failed' => '失败',
  _ => '未开始',
};

/// 目標那一行的名稱（Goal.tsx 的 goalLabel）。
String goalLabel(Goal goal, {required bool auto}) {
  final (:done, :total) = goalProgress(goal);
  return auto ? '自动目标：${goal.text}。CLI 任务已完成 $done/$total' : '目标：${goal.text}。完成条件已确认 $done/$total';
}

/// 設定目標的面板一打開時的內容（GoalSheet 的初始值）：有目標時照它；還沒有目標時照先填好的（自動目標的「设为我的
/// 目标」，照設定的上限截短：目標 300 字、條件 200 字、最多 12 條）；都沒有時兩條空的條件。
({String text, List<({String? id, String text})> conditions}) goalFormOf(Goal? goal, Goal? draft) {
  String cut(String text, int limit) => text.length > limit ? text.substring(0, limit) : text;
  return (
    text: goal?.text ?? (draft == null ? '' : cut(draft.text, goalChars)),
    conditions: goal != null && goal.conditions.isNotEmpty
        ? [for (final condition in goal.conditions) (id: condition.id, text: condition.text)]
        : draft != null && draft.conditions.isNotEmpty
        ? [
            for (final condition in draft.conditions.take(conditionLimit))
              (id: null, text: cut(condition.text, conditionChars)),
          ]
        : [(id: null, text: ''), (id: null, text: '')],
  );
}
