// 團隊右側欄「任务」分頁的分組與搜尋（logic/team_task_groups.dart）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_task_groups.dart';

TeamTask _task(
  int n, {
  String status = 'done',
  String? batch,
  String? rework,
  String? wait,
  int? deliveredAt,
  String? attention,
  String? title,
}) => TeamTask.fromJson({
  'id': 'task_$n',
  'teamId': 'team_1',
  'code': 'T$n',
  'title': title ?? '任务 $n',
  'status': status,
  'createdAt': n * 1000,
  'updatedAt': n * 1000,
  'batchId': ?batch,
  'reworkOf': ?rework,
  'waitReason': ?wait,
  'deliveredAt': ?deliveredAt,
  if (attention != null)
    'attention': {'id': 'a$n', 'taskId': 'task_$n', 'attemptId': 'x', 'kind': attention, 'since': 1},
});

TeamBatch _batch(String id, String status, {int ended = 0, String? commit, String title = ''}) => TeamBatch.fromJson({
  'id': id,
  'title': title,
  'status': status,
  'startedAt': 1,
  'updatedAt': ended,
  'endedAt': status == 'merged' || status == 'cancelled' ? ended : null,
  'mergedCommit': ?commit,
});

void main() {
  test('TeamTask 读 requirementId、batchId、reworkOf、waitReason；旧的执行内核没有时为空', () {
    final task = TeamTask.fromJson({
      'id': 't',
      'code': 'T9',
      'title': 'x',
      'status': 'pending',
      'requirementId': 'R2',
      'batchId': 'B7',
      'reworkOf': 'T3',
      'waitReason': '等待资源：本机可用内存 0.9 GB，低于 1.1 GB',
    });
    expect(
      (task.requirementId, task.batchId, task.reworkOf, task.waitReason),
      ('R2', 'B7', 'T3', '等待资源：本机可用内存 0.9 GB，低于 1.1 GB'),
    );
    final old = TeamTask.fromJson({'id': 't', 'code': 'T1', 'title': 'x', 'status': 'done'});
    expect((old.requirementId, old.batchId, old.reworkOf, old.waitReason), (null, null, null, null));
    expect(
      TeamBatch.fromJson({'id': 'B1', 'status': 'merged', 'mergedCommit': 'abc1234def'}).mergedCommit,
      'abc1234def',
    );
  });

  test('分组：需要处理照紧急程度排，进行中、本批已完成、历史批次（新的在前、未归批在最后）、已取消', () {
    final tasks = [
      _task(1, batch: 'B1'),
      _task(2, batch: 'B1'),
      _task(3, status: 'cancelled', batch: 'B1'),
      _task(4, batch: 'B2'),
      _task(5),
      _task(6, batch: 'B3'),
      _task(7, batch: 'B3', status: 'running'),
      _task(8, batch: 'B3', status: 'blocked'),
      _task(9, batch: 'B3', status: 'waiting_approval'),
      _task(10, batch: 'B3', status: 'running', attention: 'noProgress'),
      _task(11, batch: 'B3', status: 'running', attention: 'exited'),
      _task(12, batch: 'B3', status: 'pending', rework: 'T6'),
      _task(13, batch: 'B9', status: 'done'),
    ];
    final batches = [
      _batch('B1', 'merged', ended: 100, commit: 'abcdef1234', title: '登录改版'),
      _batch('B2', 'cancelled', ended: 200),
      _batch('B3', 'running', ended: 300),
    ];
    final groups = groupTeamTasks(tasks, batches);
    // 嚴重異常、等你批准、其他異常、已暫停。
    expect(groups.attention.map((t) => t.code), ['T11', 'T9', 'T10', 'T8']);
    expect(groups.active.map((t) => t.code), ['T12', 'T7']);
    expect(groups.current, hasLength(1));
    expect(groups.current.single.batch!.id, 'B3');
    expect(groups.current.single.done.map((t) => t.code), ['T6']);
    expect(currentBatchTitle(groups.current.single), '本批 B3 已完成 1/7');
    // 歷史批次：摘要裡沒有的 B9（已結束，只知道編號，任務最後更新 13000）最新、B2（200）、B1（100）；沒有批次的放「未归批」。
    expect(groups.history.map((g) => g.batch?.id), ['B9', 'B2', 'B1', null]);
    expect(historyBatchTitle(groups.history[0]), 'B9 · 1 项');
    groups.history.removeAt(0);
    expect(groups.history[1].done.map((t) => t.code), ['T2', 'T1']);
    expect(groups.history[1].total, 2, reason: '不算已取消的');
    expect(historyBatchTitle(groups.history[1]), 'B1 · 登录改版 · 已合入 abcdef1 · 2 项');
    expect(historyBatchTitle(groups.history[0]), 'B2 · 已取消 · 1 项');
    expect(groups.history[2].done.map((t) => t.code), ['T5']);
    expect(historyBatchTitle(groups.history[2]), '未归批 · 1 项');
    expect(groups.cancelled.map((t) => t.code), ['T3']);
    expect(groups.history.map((g) => g.key), ['batch:B2', 'batch:B1', 'batch:']);
  });

  test('没有看守能力时不照 attention 分；旧的执行内核没有批次时已完成的都是未归批', () {
    final groups = groupTeamTasks(
      [_task(1, status: 'running', attention: 'exited'), _task(2)],
      const [],
      watchdog: false,
    );
    expect(groups.attention, isEmpty);
    expect(groups.active.map((t) => t.code), ['T1']);
    expect(groups.current, isEmpty);
    expect(groups.history.single.batch, isNull);
    expect(groupTeamTasks(const [], const []).isEmpty, isTrue);
  });

  test('任务列的状态：等待资源、已送达、排队中、执行中', () {
    // 後端寫進 wait_reason 的是整段原因（server/src/teams/admission.rs）。
    expect(
      teamTaskRowStatus(_task(1, status: 'pending', wait: '等待资源：本机可用内存 0.9 GB，低于 1.1 GB', deliveredAt: 5)),
      '等待资源',
    );
    expect(teamTaskRowStatus(_task(1, status: 'pending', wait: '启动失败：恢复失败（将于 1 分钟后重试）')), '启动失败');
    // 舊的寫法（代碼）或未帶全形冒號前綴的文字不算。
    expect(teamTaskRowStatus(_task(1, status: 'pending', wait: 'waiting_resources')), '排队中');
    expect(teamTaskRowStatus(_task(1, status: 'pending', wait: '等待资源')), '排队中');
    expect(teamTaskRowStatus(_task(1, status: 'pending', wait: '启动失败')), '排队中');
    expect(teamTaskRowStatus(_task(1, status: 'pending', deliveredAt: 5)), '已送达');
    expect(teamTaskRowStatus(_task(1, status: 'pending')), '排队中');
    expect(teamTaskRowStatus(_task(1, status: 'running')), '执行中');
    expect(teamTaskRowStatus(_task(1, status: 'blocked')), '已暂停');
  });

  test('搜索：编号或标题，不分大小写，跨所有分组，从新到旧；空的时候回到分组', () {
    final tasks = [
      _task(1, title: '登录页改版'),
      _task(12, status: 'cancelled', title: '接口重试'),
      _task(21, status: 'running', title: 'Login API'),
    ];
    expect(searchTeamTasks(tasks, '  '), isNull);
    expect(searchTeamTasks(tasks, 't1')!.map((t) => t.code), ['T12', 'T1']);
    expect(searchTeamTasks(tasks, 'login')!.map((t) => t.code), ['T21']);
    expect(searchTeamTasks(tasks, '改版')!.map((t) => t.code), ['T1']);
    expect(searchTeamTasks(tasks, '没有'), isEmpty);
  });

  test('历史批次按实际列出的已完成任务计数；无已完成任务的已结束或未知批次不列空组', () {
    final tasks = [
      _task(1, batch: 'B1'),
      _task(2, batch: 'B1'),
      _task(3, batch: 'B1', status: 'running'),
      _task(4, batch: 'B1', status: 'blocked'),
      _task(5, batch: 'B1', status: 'cancelled'),
      // B2 已取消且底下只有未完成的任務：照常列在需要处理與进行中，历史批次不列空的 B2。
      _task(6, batch: 'B2', status: 'blocked'),
      _task(7, batch: 'B2', status: 'pending'),
      // B9 不在批次清單且只有執行中任務：不列空組。
      _task(8, batch: 'B9', status: 'running'),
    ];
    final batches = [
      _batch('B1', 'merged', ended: 100, commit: 'abcdef1234', title: '登录改版'),
      _batch('B2', 'cancelled', ended: 200, title: '空批次'),
    ];
    final groups = groupTeamTasks(tasks, batches);
    expect(groups.attention.map((t) => t.code), ['T6', 'T4']);
    expect(groups.active.map((t) => t.code), ['T8', 'T7', 'T3']);
    expect(groups.cancelled.map((t) => t.code), ['T5']);
    expect(groups.history, hasLength(1));
    expect(groups.history.single.batch!.id, 'B1');
    expect(groups.history.single.done.map((t) => t.code), ['T2', 'T1']);
    expect(groups.history.single.total, 2);
    expect(historyBatchTitle(groups.history.single), 'B1 · 登录改版 · 已合入 abcdef1 · 2 项');
  });
}
