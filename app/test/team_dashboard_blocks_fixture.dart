// 團隊面板其餘九個區塊的假資料：
// 獨立成檔以避免與 team_dashboard_fixture.dart 衝突。時間固定以 [dashboardNow] 往回推算。
import 'package:tap_code/logic/team_dashboard.dart';
import 'package:tap_code/logic/team_dashboard_blocks.dart';

import 'team_dashboard_fixture.dart' show ago, dashboardNow, sampleDashboardJson;

const _minute = 60 * 1000;
const _hour = 60 * _minute;
const _day = 24 * _hour;

DashboardWindow sampleBlocksWindow({String range = '7d', String bucket = 'day', int tz = 480}) =>
    DashboardWindow(from: ago(7 * _day), to: dashboardNow, range: DashboardRange.parse(range), bucket: bucket, tz: tz);

/// 7 天的分桶時間（照 UTC+8 當地零點對齊，由舊到新，最後一桶是今天 00:00，嚴格早於 `window.to`）。
List<int> sampleDayBuckets({int tz = 480}) {
  final offset = tz * 60000;
  final todayStart = ((dashboardNow + offset) ~/ _day) * _day - offset;
  return [for (var i = 6; i >= 0; i--) todayStart - i * _day];
}

/// 品質（3 項驗證，含缺值斷線與中斷次數；審查按批次＋明細；偶發失敗）。
Map<String, dynamic> sampleQualityJson({bool fourVerifies = false, bool noFlaky = false}) {
  final days = sampleDayBuckets();
  final names = ['后端测试', 'Flutter 整套测试', 'Flutter 网页版', if (fourVerifies) '部署脚本检查'];
  final byName = [
    {
      'name': '后端测试',
      'passed': 45,
      'failed': 37,
      'interrupted': 0,
      'passRate': 0.549,
      'firstPassed': 51,
      'firstTotal': 72,
      'firstPassRate': 0.708,
    },
    {
      'name': 'Flutter 整套测试',
      'passed': 36,
      'failed': 13,
      'interrupted': 3,
      'passRate': 0.735,
      'firstPassed': 34,
      'firstTotal': 44,
      'firstPassRate': 0.773,
    },
    {
      'name': 'Flutter 网页版',
      'passed': 63,
      'failed': 3,
      'interrupted': 0,
      'passRate': 0.955,
      'firstPassed': 60,
      'firstTotal': 63,
      'firstPassRate': 0.952,
    },
    if (fourVerifies)
      {
        'name': '部署脚本检查',
        'passed': 18,
        'failed': 2,
        'interrupted': 0,
        'passRate': 0.9,
        'firstPassed': 17,
        'firstTotal': 19,
        'firstPassRate': 0.895,
      },
  ];

  // 第 2 桶（days[2]）刻意留空「后端测试」與「Flutter 整套测试」以驗證斷線不補 0。
  final series = [
    {
      'at': days[0],
      'byName': {
        '后端测试': {'passed': 4, 'failed': 4, 'firstPassed': 3, 'firstTotal': 6},
        'Flutter 整套测试': {'passed': 5, 'failed': 2, 'firstPassed': 4, 'firstTotal': 6},
        'Flutter 网页版': {'passed': 9, 'failed': 1, 'firstPassed': 8, 'firstTotal': 9},
        if (fourVerifies) '部署脚本检查': {'passed': 3, 'failed': 0, 'firstPassed': 3, 'firstTotal': 3},
      },
    },
    {
      'at': days[1],
      'byName': {
        '后端测试': {'passed': 6, 'failed': 3, 'firstPassed': 5, 'firstTotal': 7},
        'Flutter 整套测试': {'passed': 6, 'failed': 1, 'firstPassed': 5, 'firstTotal': 6},
        'Flutter 网页版': {'passed': 10, 'failed': 0, 'firstPassed': 10, 'firstTotal': 10},
        if (fourVerifies) '部署脚本检查': {'passed': 2, 'failed': 1, 'firstPassed': 2, 'firstTotal': 3},
      },
    },
    {
      'at': days[2],
      'byName': {
        'Flutter 网页版': {'passed': 8, 'failed': 0, 'firstPassed': 8, 'firstTotal': 8},
      },
    },
    {
      'at': days[3],
      'byName': {
        '后端测试': {'passed': 5, 'failed': 5, 'firstPassed': 4, 'firstTotal': 8},
        'Flutter 整套测试': {'passed': 4, 'failed': 2, 'firstPassed': 4, 'firstTotal': 5},
        'Flutter 网页版': {'passed': 9, 'failed': 1, 'firstPassed': 8, 'firstTotal': 9},
        if (fourVerifies) '部署脚本检查': {'passed': 4, 'failed': 0, 'firstPassed': 4, 'firstTotal': 4},
      },
    },
    {
      'at': days[4],
      'byName': {
        '后端测试': {'passed': 7, 'failed': 3, 'firstPassed': 6, 'firstTotal': 8},
        'Flutter 整套测试': {'passed': 7, 'failed': 2, 'firstPassed': 6, 'firstTotal': 8},
        'Flutter 网页版': {'passed': 11, 'failed': 0, 'firstPassed': 11, 'firstTotal': 11},
        if (fourVerifies) '部署脚本检查': {'passed': 3, 'failed': 1, 'firstPassed': 2, 'firstTotal': 3},
      },
    },
    {
      'at': days[5],
      'byName': {
        '后端测试': {'passed': 5, 'failed': 6, 'firstPassed': 4, 'firstTotal': 9},
        'Flutter 整套测试': {'passed': 6, 'failed': 3, 'firstPassed': 5, 'firstTotal': 7},
        'Flutter 网页版': {'passed': 8, 'failed': 1, 'firstPassed': 7, 'firstTotal': 8},
        if (fourVerifies) '部署脚本检查': {'passed': 3, 'failed': 0, 'firstPassed': 3, 'firstTotal': 3},
      },
    },
    {
      'at': days[6],
      'byName': {
        '后端测试': {'passed': 4, 'failed': 6, 'firstPassed': 2, 'firstTotal': 6},
        'Flutter 整套测试': {'passed': 8, 'failed': 3, 'firstPassed': 6, 'firstTotal': 9},
        'Flutter 网页版': {'passed': 8, 'failed': 0, 'firstPassed': 8, 'firstTotal': 8},
        if (fourVerifies) '部署脚本检查': {'passed': 3, 'failed': 0, 'firstPassed': 3, 'firstTotal': 3},
      },
    },
  ];

  return {
    'verify': {'names': names, 'byName': byName, 'series': series},
    'flaky': noFlaky
        ? {'failed': 12, 'passedOnRerun': 0, 'tests': <Object>[]}
        : {
            'failed': 53,
            'passedOnRerun': 9,
            'tests': [
              {
                'verifyName': 'Flutter 整套测试',
                'test': 'test/agent_accounts_test.dart :: 切换账号后重连状态',
                'failed': 5,
                'passedOnRerun': 3,
                'lastAt': ago(18 * _hour),
                'branch': 'team/agy-approval',
              },
              {
                'verifyName': '后端测试',
                'test': 'teams::tests::watchdog_no_progress_debounce',
                'failed': 3,
                'passedOnRerun': 2,
                'lastAt': ago(2 * _day),
                'branch': 'team/dashboard-data',
              },
              {
                'verifyName': 'Flutter 整套测试',
                'test': 'test/sidebar_test.dart :: 折叠项目后展开保持滚动',
                'failed': 1,
                'passedOnRerun': 1,
                'lastAt': ago(3 * _day),
                'branch': 'team/team-sessions-apart',
              },
            ],
          },
    'reviews': {
      'count': 9,
      'must': 4,
      'should': 11,
      'optional': 6,
      'firstPassRate': 0.55,
      'openMust': 1,
      'byBatch': [
        {'batchId': 'B5', 'must': 0, 'should': 2, 'optional': 1},
        {'batchId': 'B7', 'must': 2, 'should': 3, 'optional': 1},
        {'batchId': 'B6', 'must': 1, 'should': 6, 'optional': 3},
        {'batchId': 'B8', 'must': 1, 'should': 0, 'optional': 1},
      ],
      'items': [
        {
          'taskId': 'id_T282',
          'code': 'T282',
          'root': 'T282',
          'must': 1,
          'should': 6,
          'optional': 3,
          'verdict': 'rework',
          'reportPath': '/var/tmp/team-reviews/t282-review.md',
          'createdAt': ago(2 * _day),
        },
        {
          'taskId': 'id_T310',
          'code': 'T310',
          'root': 'T310',
          'must': 2,
          'should': 3,
          'optional': 1,
          'verdict': 'rework',
          'reportPath': '/var/tmp/team-reviews/t310-review.md',
          'createdAt': ago(16 * _hour),
        },
        {
          'taskId': 'id_T313',
          'code': 'T313',
          'root': 'T310',
          'must': 0,
          'should': 0,
          'optional': 0,
          'verdict': 'pass',
          'reportPath': '/var/tmp/team-reviews/t310-review.md',
          'createdAt': ago(10 * _hour),
        },
      ],
    },
  };
}

/// 效率与资源（等待與處理、驗證排隊與執行、build-01 佔用［預設 limit=1，可切換 limit=2］）。
Map<String, dynamic> sampleEfficiencyJson({int resourceLimit = 1, double utilization = 0.41}) {
  final days = sampleDayBuckets();
  return {
    'taskWait': {
      'count': 46,
      'p50': 1698,
      'p90': 3088,
      'series': [
        {'at': days[0], 'p50': 1400, 'count': 5},
        {'at': days[1], 'p50': 2200, 'count': 8},
        {'at': days[2], 'p50': 1600, 'count': 7},
        {'at': days[3], 'p50': null, 'count': 0},
        {'at': days[4], 'p50': 1900, 'count': 9},
        {'at': days[5], 'p50': 1500, 'count': 6},
        {'at': days[6], 'p50': 1698, 'count': 11},
      ],
    },
    'taskWork': {
      'count': 46,
      'p50': 1725239,
      'p90': 23313536,
      'series': [
        {'at': days[0], 'p50': 1450000, 'count': 5},
        {'at': days[1], 'p50': 2100000, 'count': 8},
        {'at': days[2], 'p50': 1680000, 'count': 7},
        {'at': days[3], 'p50': null, 'count': 0},
        {'at': days[4], 'p50': 1920000, 'count': 9},
        {'at': days[5], 'p50': 1600000, 'count': 6},
        {'at': days[6], 'p50': 1725239, 'count': 11},
      ],
    },
    'verify': [
      {
        'name': '后端测试',
        'count': 18,
        'queueP50': 16 * _minute,
        'queueP90': 42 * _minute,
        'runP50': 5 * _minute,
        'runP90': 11 * _minute,
        'turnaroundP50': 22 * _minute,
        'turnaroundP90': 51 * _minute,
      },
      {
        'name': 'Flutter 整套测试',
        'count': 12,
        'queueP50': 13 * _minute,
        'queueP90': 35 * _minute,
        'runP50': 5 * _minute,
        'runP90': 19 * _minute,
        'turnaroundP50': 19 * _minute,
        'turnaroundP90': 48 * _minute,
      },
      {
        'name': 'Flutter 网页版',
        'count': 14,
        'queueP50': 4 * _minute,
        'queueP90': 12 * _minute,
        'runP50': 2 * _minute,
        'runP90': 4 * _minute,
        'turnaroundP50': 6 * _minute,
        'turnaroundP90': 15 * _minute,
      },
    ],
    'resources': [
      {
        'name': 'build-01',
        'limit': resourceLimit,
        'utilization': utilization,
        'parallel': resourceLimit > 1 ? 1.38 : null,
        'saturation': resourceLimit > 1 ? 0.69 : null,
        'running': resourceLimit > 1 ? 2 : 1,
        'queued': 2,
        'series': [
          {'at': days[0], 'utilization': 0.28},
          {'at': days[1], 'utilization': 0.54},
          {'at': days[2], 'utilization': 0.35},
          {'at': days[3], 'utilization': 0.62},
          {'at': days[4], 'utilization': 0.48},
          {'at': days[5], 'utilization': 0.33},
          {'at': days[6], 'utilization': utilization},
        ],
      },
    ],
  };
}

/// Token 與花費（2.3 節）：三個 CLI 兩層同色、每日堆疊。
Map<String, dynamic> sampleUsageJson({bool costPartial = false}) {
  final days = sampleDayBuckets();
  return {
    'generatedAt': dashboardNow,
    'window': {'from': ago(7 * _day), 'to': dashboardNow, 'range': '7d', 'bucket': 'day', 'tz': 480},
    'byAgent': [
      {
        'agent': 'claude',
        'input': 1850000,
        'output': 420000,
        'cache': 9400000,
        'costUsd': 41.2,
        'costPartial': false,
        'series': [
          {'at': days[0], 'input': 210000, 'output': 52000, 'costUsd': 4.8},
          {'at': days[1], 'input': 310000, 'output': 78000, 'costUsd': 7.4},
          {'at': days[2], 'input': 260000, 'output': 61000, 'costUsd': 6.1},
          {'at': days[3], 'input': 180000, 'output': 42000, 'costUsd': 4.2},
          {'at': days[4], 'input': 350000, 'output': 80000, 'costUsd': 8.2},
          {'at': days[5], 'input': 240000, 'output': 48000, 'costUsd': 5.1},
          {'at': days[6], 'input': 300000, 'output': 59000, 'costUsd': 5.4},
        ],
      },
      {
        'agent': 'codex',
        'input': 980000,
        'output': 260000,
        'cache': 3100000,
        'costUsd': 18.0,
        'costPartial': false,
        'series': [
          {'at': days[0], 'input': 120000, 'output': 32000, 'costUsd': 2.2},
          {'at': days[1], 'input': 160000, 'output': 42000, 'costUsd': 3.1},
          {'at': days[2], 'input': 140000, 'output': 35000, 'costUsd': 2.5},
          {'at': days[3], 'input': 90000, 'output': 24000, 'costUsd': 1.7},
          {'at': days[4], 'input': 190000, 'output': 50000, 'costUsd': 3.6},
          {'at': days[5], 'input': 130000, 'output': 37000, 'costUsd': 2.4},
          {'at': days[6], 'input': 150000, 'output': 40000, 'costUsd': 2.5},
        ],
      },
      {
        'agent': 'agy',
        'input': 420000,
        'output': 110000,
        'cache': 850000,
        'costUsd': 6.1,
        'costPartial': costPartial,
        'series': [
          {'at': days[0], 'input': 50000, 'output': 14000, 'costUsd': 0.7},
          {'at': days[1], 'input': 75000, 'output': 20000, 'costUsd': 1.1},
          {'at': days[2], 'input': 60000, 'output': 15000, 'costUsd': 0.8},
          {'at': days[3], 'input': 40000, 'output': 10000, 'costUsd': 0.6},
          {'at': days[4], 'input': 80000, 'output': 22000, 'costUsd': 1.2},
          {'at': days[5], 'input': 55000, 'output': 14000, 'costUsd': 0.8},
          {'at': days[6], 'input': 60000, 'output': 15000, 'costUsd': 0.9},
        ],
      },
    ],
  };
}

/// 成員與額度（覆蓋：工作中、等待批准琥珀、額度用完危險色、休假中、同 profile 跨 CLI 去重）。
List<Map<String, dynamic>> sampleMembersJson() {
  // dashboardNow 是 UTC+8 的 2026/12/08 14:45 左右；18:00 重置就是同天晚些時候。
  // 注意後端差異：limits[].resetsAt 是 Unix 秒，quota.resetsAt 是毫秒。
  final todayResetMs = dashboardNow + 3 * _hour + 15 * _minute;
  final todayResetSec = todayResetMs ~/ 1000;
  final fourDaysSec = (dashboardNow + 4 * _day) ~/ 1000;
  final twoDaysSec = (dashboardNow + 2 * _day) ~/ 1000;
  final wednesdayReturn = dashboardNow + 2 * _day;
  return [
    {
      'sessionId': 's_lead',
      'displayName': '统筹',
      'role': 'leader',
      'agent': 'claude',
      'profile': 'default',
      'load': {'open': 1, 'queued': 0},
      'done': 6,
      'reworkDone': 0,
      'reworks': 0,
      'reviews': {'latest': null, 'average': null, 'series': <Object>[]},
      'state': {
        'liveState': 'running',
        'attention': null,
        'vacation': null,
        'sleepingAt': null,
        'quota': null,
        // Claude 實際送出 five_hour／seven_day 且不帶 windowMinutes；這裡給统筹較舊的 five_hour 讀數以驗證合併取最新。
        'limits': [
          {'kind': 'five_hour', 'usedPercent': 18.0, 'resetsAt': todayResetSec - 3600},
          {'kind': 'seven_day', 'usedPercent': 58.0, 'resetsAt': fourDaysSec},
        ],
        'context': {'tokens': 112000, 'window': 200000},
      },
    },
    {
      'sessionId': 's_fe',
      'displayName': '前端',
      'role': 'member',
      'agent': 'claude',
      'profile': 'default',
      'load': {'open': 1, 'queued': 0},
      'done': 9,
      'reworkDone': 2,
      'reworks': 1,
      'reviews': {
        'latest': 86,
        'average': 82.5,
        'series': [
          {'at': ago(5 * _day), 'score': 78},
          {'at': ago(3 * _day), 'score': 83},
          {'at': ago(1 * _day), 'score': 86},
        ],
      },
      'state': {
        'liveState': 'running',
        'attention': null,
        'vacation': null,
        'sleepingAt': null,
        'quota': null,
        'limits': [
          {'kind': 'five_hour', 'usedPercent': 42.0, 'resetsAt': todayResetSec},
        ],
        'context': {'tokens': 82000, 'window': 200000},
      },
    },
    {
      'sessionId': 's_be',
      'displayName': '后端',
      'role': 'member',
      'agent': 'codex',
      'profile': 'default',
      'load': {'open': 1, 'queued': 1},
      'done': 7,
      'reworkDone': 0,
      'reworks': 0,
      'reviews': {
        'latest': 82,
        'average': 80.0,
        'series': [
          {'at': ago(4 * _day), 'score': 76},
          {'at': ago(2 * _day), 'score': 82},
          {'at': ago(1 * _day), 'score': 82},
        ],
      },
      'state': {
        'liveState': 'waiting_approval',
        // 等批准超過 5 分鐘後同時帶有 awaitingApproval 事故，仍應呈現琥珀色。
        'attention': {'kind': 'awaitingApproval', 'reason': '成员正在等待批准', 'since': ago(8 * _minute)},
        'vacation': null,
        'sleepingAt': null,
        'quota': null,
        'limits': [
          {'kind': 'secondary', 'usedPercent': 91.0, 'resetsAt': twoDaysSec, 'windowMinutes': 10080},
        ],
        'context': {'tokens': 36000, 'window': 200000},
      },
    },
    {
      'sessionId': 's_full',
      'displayName': '全栈',
      'role': 'member',
      'agent': 'agy',
      'profile': 'default',
      'load': {'open': 1, 'queued': 0},
      'done': 5,
      'reworkDone': 1,
      'reworks': 2,
      'reviews': {
        'latest': 74,
        'average': 75.0,
        'series': [
          {'at': ago(4 * _day), 'score': 79},
          {'at': ago(2 * _day), 'score': 72},
          {'at': ago(1 * _day), 'score': 74},
        ],
      },
      'state': {
        'liveState': 'quota_exhausted',
        'attention': null,
        'vacation': null,
        'sleepingAt': null,
        'quota': {'exhausted': true, 'label': 'agy 额度', 'resetsAt': todayResetMs},
        'limits': <Object>[],
        'context': {'tokens': 60000, 'window': 200000},
      },
    },
    {
      'sessionId': 's_qa',
      'displayName': '测试',
      'role': 'member',
      'agent': 'codex',
      'profile': 'default',
      'load': {'open': 0, 'queued': 0},
      'done': 3,
      'reworkDone': 0,
      'reworks': 0,
      'reviews': {'latest': null, 'average': null, 'series': <Object>[]},
      'state': {
        'liveState': 'vacation',
        'attention': null,
        'vacation': {'until': wednesdayReturn, 'note': '休假'},
        'sleepingAt': null,
        'quota': null,
        'limits': [
          {'kind': 'secondary', 'usedPercent': 91.0, 'resetsAt': twoDaysSec, 'windowMinutes': 10080},
        ],
        'context': null,
      },
    },
  ];
}

DashboardQuality sampleQuality({bool fourVerifies = false, bool noFlaky = false}) =>
    DashboardQuality.fromJson(sampleQualityJson(fourVerifies: fourVerifies, noFlaky: noFlaky));

DashboardEfficiency sampleEfficiency({int resourceLimit = 1, double utilization = 0.41}) =>
    DashboardEfficiency.fromJson(sampleEfficiencyJson(resourceLimit: resourceLimit, utilization: utilization));

DashboardUsageReport sampleUsageReport({bool costPartial = false}) =>
    DashboardUsageReport.fromJson(sampleUsageJson(costPartial: costPartial));

List<DashboardMember> sampleMembers() => [for (final item in sampleMembersJson()) DashboardMember.fromJson(item)];

/// 完整 13 區塊的面板假資料（結合 `sampleDashboardJson` 與九區塊假資料，保留 `quality.rework.avgRounds`）。
Map<String, dynamic> sampleFullDashboardJson({String range = '7d'}) {
  final base = sampleDashboardJson(range: range);
  final quality = Map<String, dynamic>.from(sampleQualityJson())
    ..['rework'] = (base['quality'] as Map<String, dynamic>)['rework'];
  return {...base, 'quality': quality, 'efficiency': sampleEfficiencyJson(), 'members': sampleMembersJson()};
}
