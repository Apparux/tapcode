// 搬自 web/src/review.test.ts（自動目標：同一批案例、同樣的預期值），另加放進輸入卡的那段話、設定目標面板的初始值與
// 送出去的 JSON。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/review.dart';
import 'package:tap_code/logic/transcript.dart';

Timeline timeline(List<Task> tasks, {String? title, Plan? plan}) =>
    Timeline(items: [], tasks: tasks, title: title, plan: plan);

void main() {
  group('自動目標（CLI 的任務清單）', () {
    test('沒有任務清單時沒有', () {
      expect(planGoal(timeline([])), isNull);
      expect(planGoal(timeline([Task(id: '1', subject: '  ', status: 'pending')])), isNull);
    });

    test('任務就是完成條件，做完的自動打勾；目標寫清單開始的那一輪提問', () {
      final goal = planGoal(
        timeline(
          [
            Task(id: '1', subject: '定位遮挡原因', status: 'completed'),
            Task(id: '2', subject: '改成按可视视口定位', status: 'in_progress'),
            Task(id: '3', subject: '跑测试', status: 'pending'),
          ],
          plan: (text: '修复登录页在手机上键盘遮挡输入框的问题', earlier: null),
          title: '修复登录页键盘遮挡',
        ),
      )!;
      expect(goal.text, '修复登录页在手机上键盘遮挡输入框的问题');
      expect(
        [for (final item in goal.conditions) (item.text, item.done, item.state)],
        [('定位遮挡原因', true, 'completed'), ('改成按可视视口定位', false, 'in_progress'), ('跑测试', false, 'pending')],
      );
      expect(goalProgress(goal), (done: 1, total: 3));
    });

    test('清單裡留著的、更早那份計畫做完的任務不算', () {
      final goal = planGoal(
        timeline(
          [
            Task(id: '1', subject: '旧的一项', status: 'completed'),
            Task(id: '2', subject: '又打开的旧的一项', status: 'in_progress'),
            Task(id: '3', subject: '加导出按钮', status: 'pending'),
          ],
          plan: (text: '再加一个导出按钮', earlier: ['1', '2']),
        ),
      )!;
      expect([for (final item in goal.conditions) item.text], ['又打开的旧的一项', '加导出按钮']);
    });

    test('不知道是哪一輪開始的：用對話標題', () {
      final goal = planGoal(timeline([Task(id: '1', subject: '改样式', status: 'pending')], title: '修复登录页键盘遮挡'))!;
      expect(goal.text, '修复登录页键盘遮挡');
    });

    test('連對話標題也沒有：寫「这一轮的计划」；自動目標裡一項的狀態怎麼念', () {
      final goal = planGoal(
        timeline([
          Task(id: '1', subject: '改样式', status: ''),
          Task(id: '2', subject: '跑测试', status: 'in_progress'),
          Task(id: '3', subject: '提交', status: 'completed'),
        ]),
      )!;
      expect(goal.text, '这一轮的计划');
      expect([for (final item in goal.conditions) conditionStateLabel(item)], ['未开始', '进行中', '已完成']);
    });
    test('自動目標全部任務完成後，對話頂部不再常駐（交付卡仍可讀取 planGoal）', () {
      final doneTimeline = timeline(
        [Task(id: '1', subject: '改样式', status: 'completed'), Task(id: '2', subject: '跑测试', status: 'completed')],
        plan: (text: '优化卡片', earlier: null),
      );
      expect(planGoal(doneTimeline), isNotNull);
      expect(activePlanGoal(doneTimeline), isNull);

      final runningTimeline = timeline([
        Task(id: '1', subject: '改样式', status: 'completed'),
        Task(id: '2', subject: '跑测试', status: 'in_progress'),
      ]);
      expect(activePlanGoal(runningTimeline), isNotNull);
    });

    test('agy 標成跳過、失敗的任務也算走完：只剩它們與做完的時對話頂部不再常駐，狀態照實念出', () {
      final finished = timeline([
        Task(id: '0', subject: '读代码', status: 'completed'),
        Task(id: '1', subject: '补文档', status: 'skipped'),
        Task(id: '2', subject: '跑测试', status: 'failed'),
      ]);
      expect(activePlanGoal(finished), isNull);
      final goal = planGoal(finished)!;
      expect(goalProgress(goal), (done: 1, total: 3));
      expect([for (final item in goal.conditions) conditionStateLabel(item)], ['已完成', '已跳过', '失败']);
    });

    test('清單只在一輪裡有效的 CLI（agy）：清單是之前那一輪留下的時，沒走完也不再常駐', () {
      final stale = timeline([
        Task(id: '0', subject: '读代码', status: 'completed'),
        Task(id: '1', subject: '收尾', status: 'in_progress'),
      ])..tasksStale = true;
      expect(activePlanGoal(stale, turnTasks: true), isNull);
      expect(activePlanGoal(stale), isNotNull);
      expect(activePlanGoal(stale..tasksStale = false, turnTasks: true), isNotNull);
    });
  });

  const goal = Goal(
    text: '移动端登录体验可用',
    conditions: [
      GoalCondition(id: 'c1', text: 'iOS 与 Android 布局正常', done: true),
      GoalCondition(id: 'c2', text: '错误提示清楚'),
    ],
  );

  test('目標寫成給 CLI 的一段話：確認過的條件註明「已确认」', () {
    expect(
      goalPrompt(goal),
      '目标：移动端登录体验可用\n'
      '完成条件：\n'
      '1. iOS 与 Android 布局正常（已确认）\n'
      '2. 错误提示清楚\n'
      '请围绕这个目标工作。做完后逐条说明每个完成条件是怎么验证的（跑了什么命令、结果如何）；没有验证过的写“未验证”。',
    );
    expect(goalPrompt(const Goal(text: '只有一句')), '目标：只有一句\n请围绕这个目标工作。做完后逐条说明每个完成条件是怎么验证的（跑了什么命令、结果如何）；没有验证过的写“未验证”。');
  });

  test('放进输入框：草稿是空的就換成那段話；有草稿時接在後面（補一個空格、換一行，最後補一個空格）', () {
    final text = goalPrompt(goal);
    expect(withGoal('', goal), text);
    expect(withGoal('  \n', goal), text);
    expect(withGoal('先看看', goal), '先看看 \n$text ');
    expect(withGoal('先看看\n', goal), '先看看\n\n$text ');
  });

  test('目標那一行的名稱', () {
    expect(goalLabel(goal, auto: false), '目标：移动端登录体验可用。完成条件已确认 1/2');
    expect(goalLabel(goal, auto: true), '自动目标：移动端登录体验可用。CLI 任务已完成 1/2');
  });

  test('設定目標的面板一打開：照現在的目標、自動目標先填好的（截到上限），都沒有時兩條空的條件', () {
    final form = goalFormOf(goal, null);
    expect(form.text, '移动端登录体验可用');
    expect(
      [for (final item in form.conditions) (item.id, item.text)],
      [('c1', 'iOS 与 Android 布局正常'), ('c2', '错误提示清楚')],
    );
    final draft = Goal(
      text: '长' * 320,
      conditions: [for (var index = 0; index < 14; index++) GoalCondition(id: '$index', text: '条' * 210)],
    );
    final filled = goalFormOf(null, draft);
    expect(filled.text.length, goalChars);
    expect(filled.conditions, hasLength(conditionLimit));
    expect(filled.conditions.every((item) => item.id == null && item.text.length == conditionChars), isTrue);
    final empty = goalFormOf(null, null);
    expect(empty.text, '');
    expect([for (final item in empty.conditions) (item.id, item.text)], [(null, ''), (null, '')]);
    // 現在的目標沒有條件時照網頁端接著看先填好的（`goal?.conditions.length ? … : draft?.conditions.length ? …`）；目標的字
    // 照現在的。
    final mixed = goalFormOf(const Goal(text: '只有一句'), draft);
    expect(mixed.text, '只有一句');
    expect(mixed.conditions, hasLength(conditionLimit));
    expect(goalFormOf(const Goal(text: '只有一句'), null).conditions, hasLength(2));
  });

  test('送出去的 JSON：新加的條件沒有 id；接口的路徑', () {
    expect(goalBody((text: '目标', conditions: [(id: 'c1', text: '留着的'), (id: null, text: '新加的')])), {
      'text': '目标',
      'conditions': [
        {'id': 'c1', 'text': '留着的'},
        {'text': '新加的'},
      ],
    });
    expect(goalPath('a/b'), '/sessions/a%2Fb/goal');
    expect(conditionPath('s', 'c 1'), '/sessions/s/goal/conditions/c%201');
  });
}
