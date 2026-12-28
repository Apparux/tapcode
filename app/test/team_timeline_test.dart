// 團隊流程「按时间」視圖元件測試：
// 涵蓋在等你 → 正在進行（含兩輪間停下「已停下 …」與 paused「已暂停 …」）→ 分時段完成與節點流（絕不混入進行中或暫停任務）、
// cancelled 灰色「已取消」標記、底色與文字對比度 >= 4.5:1、批次合入與驗證勾號對齊、
// 忙碌時段收合保留失敗項、成員與範圍選單篩選與記憶、鍵盤展開、truncated 僅於為真時顯示，
// 以及手機雙行標題與次行左緣對齊無溢出。
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Brightness, MaterialApp, ThemeData;
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/logic/team_timeline.dart';
import 'package:tap_code/pages/team/team_flow.dart';
import 'package:tap_code/pages/team/team_timeline.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/team_flow.dart';
import 'package:tap_code/state/team_timeline.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/float_portal.dart' show FloatHost;
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/option_menu.dart' show optionMenuKey;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

double _relLum(Color c) {
  double chan(double v) => v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * chan(c.r) + 0.7152 * chan(c.g) + 0.0722 * chan(c.b);
}

double _contrastRatio(Color a, Color b) {
  final l1 = _relLum(a);
  final l2 = _relLum(b);
  return (math.max(l1, l2) + 0.05) / (math.min(l1, l2) + 0.05);
}

/// 「今天」快照：1 件開放提問等待、2 件進行中任務（1 件正在執行 10 輪、1 件兩輪之間已停下 12 分鐘）、
/// 3 件多輪已完成任務、1 個批次合入、1 次通過驗證、跨日空檔與昨日 2 件完成任務。
Map<String, dynamic> _todayTimelineJson({int? nowMs}) {
  final end = nowMs ?? DateTime.utc(2026, 12, 25, 6, 0).millisecondsSinceEpoch;
  const min = 60 * 1000;
  const hr = 60 * min;
  final start = end - 24 * hr;
  final morning = end - 140 * min;
  final yesterdayAfternoon = start + 8 * hr;

  return {
    'schema': 1,
    'teamId': 'team-demo',
    'asOf': end,
    'revision': 42,
    'lastSeq': 120,
    'digest': 'sha256:today',
    'from': start,
    'to': end,
    'earliest': yesterdayAfternoon,
    'truncated': false,
    'members': [
      {'sessionId': 's-lead', 'name': '统筹', 'agent': 'claude', 'role': 'leader', 'colorIndex': null, 'left': false},
      {'sessionId': 's-fe', 'name': '前端主力', 'agent': 'agy', 'role': 'member', 'colorIndex': 0, 'left': false},
      {'sessionId': 's-be', 'name': '后端主力', 'agent': 'codex', 'role': 'member', 'colorIndex': 1, 'left': false},
      {'sessionId': 's-fs', 'name': '全栈开发', 'agent': 'agy', 'role': 'member', 'colorIndex': 2, 'left': false},
      {'sessionId': 's-bak', 'name': '前端后备成员', 'agent': 'claude', 'role': 'member', 'colorIndex': 3, 'left': false},
      {'sessionId': 's-arch', 'name': '全栈架构专家', 'agent': 'claude', 'role': 'member', 'colorIndex': 4, 'left': false},
      {'sessionId': 's-ops', 'name': '运维成员', 'agent': 'codex', 'role': 'member', 'colorIndex': 5, 'left': false},
    ],
    'segments': [
      {
        'id': 'y-1',
        'sessionId': 's-fe',
        'taskId': 't-101',
        'taskCode': 'T101',
        'title': '文件预览的 Markdown 显示本地图片并支持跳转相对路径链接',
        'start': yesterdayAfternoon,
        'end': yesterdayAfternoon + 44 * min,
        'open': false,
        'taskStatus': 'done',
      },
      {
        'id': 'y-2',
        'sessionId': 's-fe',
        'taskId': 't-102',
        'taskCode': 'T102',
        'title': '修复文件改动刷新时 Markdown 图片闪烁与滚动位置跳动',
        'start': yesterdayAfternoon + 46 * min,
        'end': yesterdayAfternoon + 54 * min,
        'open': false,
        'taskStatus': 'done',
      },
      for (var r = 0; r < 3; r++)
        {
          'id': 'arch-$r',
          'sessionId': 's-arch',
          'taskId': 't-105',
          'taskCode': 'T105',
          'title': '团队动态分页改为群聊样式并收敛连续执行记录折叠块',
          'start': morning + r * 20 * min,
          'end': morning + r * 20 * min + 17 * min,
          'open': false,
          'taskStatus': 'done',
        },
      for (var r = 0; r < 3; r++)
        {
          'id': 'bak-$r',
          'sessionId': 's-bak',
          'taskId': 't-104',
          'taskCode': 'T104',
          'title': '左侧栏团队成员改为聊天列表样式并在团队各页统一固定配色',
          'start': morning + 4 * min + r * 22 * min,
          'end': morning + 4 * min + r * 22 * min + 19 * min,
          'open': false,
          'taskStatus': 'done',
        },
      for (var r = 0; r < 3; r++)
        {
          'id': 'fs-$r',
          'sessionId': 's-fs',
          'taskId': 't-103',
          'taskCode': 'T103',
          'title': '新增团队时间线汇总只读接口并为成员分配固定颜色编号与最近回复',
          'start': morning + 2 * min + r * 32 * min,
          'end': morning + 2 * min + r * 32 * min + 29 * min,
          'open': false,
          'taskStatus': 'done',
        },
      for (var r = 0; r < 10; r++)
        {
          'id': 'fe-run-$r',
          'sessionId': 's-fe',
          'taskId': 't-106',
          'taskCode': 'T106',
          'title': '流程分页「按时间」视图改版与成员身份头像空心圆环组件',
          'start': morning + r * 14 * min,
          'end': r == 9 ? null : morning + r * 14 * min + 12 * min,
          'open': r == 9,
          'taskStatus': 'running',
        },
      // 后端主力的進行中任務第 2 輪於 12 分鐘前結束、尚未開始第 3 輪（應留在「正在进行」顯示灰點與「已停下 12 分钟」）
      {
        'id': 'be-pause-0',
        'sessionId': 's-be',
        'taskId': 't-107',
        'taskCode': 'T107',
        'title': '核心池共享副本增量抓取校验与冲突恢复',
        'start': end - 55 * min,
        'end': end - 35 * min,
        'open': false,
        'taskStatus': 'running',
      },
      {
        'id': 'be-pause-1',
        'sessionId': 's-be',
        'taskId': 't-107',
        'taskCode': 'T107',
        'title': '核心池共享副本增量抓取校验与冲突恢复',
        'start': end - 28 * min,
        'end': end - 12 * min,
        'open': false,
        'taskStatus': 'running',
      },
    ],
    'links': [
      {
        'seq': 11,
        'kind': 'dispatch',
        'from': 's-lead',
        'to': 's-fs',
        'at': morning + 2 * min,
        'taskCode': 'T103',
        'text': '按只读事务实现 /teams/{id}/timeline 汇总投影，并写入固定颜色编号。',
      },
      {
        'seq': 18,
        'kind': 'dispatch',
        'from': 's-lead',
        'to': 's-fs',
        'at': morning + 36 * min,
        'taskCode': 'T103',
        'text': '补齐成员最近一则助手回复摘要并在旧数据缺失时保持空值。',
      },
      {
        'seq': 26,
        'kind': 'report',
        'from': 's-fs',
        'to': 's-lead',
        'at': morning + 95 * min,
        'taskCode': 'T103',
        'text': '时间线投影接口、固定色号与整合测试全部通过。',
      },
    ],
    'waits': [
      {
        'id': 'w-open-1',
        'kind': 'question',
        'sessionId': 's-arch',
        'start': end - 58 * min,
        'end': null,
        'open': true,
        'summary': '群聊样式草稿已核对，是否直接接入「团队动态」正式分页？',
      },
    ],
    'verifies': [
      {
        'id': 'vj-pass-1',
        'name': '后端与客户端直接相关测试',
        'status': 'passed',
        'start': morning + 96 * min,
        'end': morning + 100 * min,
      },
    ],
    'marks': [
      {'kind': 'batchMerged', 'ref': 'B153', 'title': '批次 B153 已合入', 'at': morning + 101 * min},
    ],
  };
}

/// 「忙碌日」快照：7 位活躍成員、4 項進行中（3 項活躍、1 項 paused「已暂停 15 分钟」）、56 項已結束任務（含 1 項 cancelled、1 項 failed、1 次失敗驗證；truncated 預設為 false）。
Map<String, dynamic> _busyTimelineJson({int? nowMs, bool truncated = false}) {
  final end = nowMs ?? DateTime.utc(2026, 12, 25, 17, 30).millisecondsSinceEpoch;
  const min = 60 * 1000;
  const hr = 60 * min;
  final start = end - 24 * hr;

  final members = [
    {'sessionId': 's-lead', 'name': '统筹', 'agent': 'claude', 'role': 'leader', 'colorIndex': null, 'left': false},
    {'sessionId': 's-arch', 'name': '全栈架构专家', 'agent': 'claude', 'role': 'member', 'colorIndex': 0, 'left': false},
    {'sessionId': 's-bak', 'name': '前端后备成员', 'agent': 'claude', 'role': 'member', 'colorIndex': 1, 'left': false},
    {'sessionId': 's-ops', 'name': '运维与发布审计', 'agent': 'agy', 'role': 'member', 'colorIndex': 2, 'left': false},
    {'sessionId': 's-fs', 'name': '全栈开发', 'agent': 'agy', 'role': 'member', 'colorIndex': 3, 'left': false},
    {'sessionId': 's-be', 'name': '后端主力', 'agent': 'codex', 'role': 'member', 'colorIndex': 4, 'left': false},
    {'sessionId': 's-fe', 'name': '前端主力', 'agent': 'agy', 'role': 'member', 'colorIndex': 5, 'left': false},
    {'sessionId': 's-be2', 'name': '后端协作成员', 'agent': 'codex', 'role': 'member', 'colorIndex': 6, 'left': false},
    {'sessionId': 's-idle', 'name': '文档成员', 'agent': 'claude', 'role': 'member', 'colorIndex': 7, 'left': false},
  ];

  final runningSpecs = [
    ('s-arch', 'T301', '客户端全套测试加速：常驻工作目录、增量编译与每日定时回归', 53, 3, 'running'),
    ('s-bak', 'T302', '截图基准瘦身：仅保留必要主题组合并合并慢速渲染用例', 48, 2, 'running'),
    ('s-ops', 'T303', '桌面客户端从配置仓库下载并安装本地执行内核流程验证', 21, 2, 'running'),
    ('s-fs', 'T304', '发布版本说明与标签自动汇总更新日志中英文条目', 38, 2, 'paused'),
  ];

  final sampleTitles = [
    '桌面客户端自更新：下载包签名校验、原子替换与自动重启衔接',
    '影响范围分析脚本：原生壳层与公钥改动不再退回全套客户端测试',
    '核心池共享文件夹：远端会话同步浮层直接切换本机分支与冲突提示',
    '新会话页手机窄屏下审批模式收缩为盾牌图标以完整显示项目与工具名',
    '共享文件夹使用说明改为图文分步卡片并导出浅色文档配图',
    '全部更新一键流程：重连后核对实际内核兼容等级并自动刷新网页',
    '版本与更新页面：签名工具订阅来源按当前频道分流探测与复制',
    '对话步骤列表在触屏设备收紧行高并保持右侧预览按钮点击热区',
  ];

  final workers = ['s-arch', 's-bak', 's-ops', 's-fs', 's-be', 's-fe', 's-be2'];
  final segments = <Map<String, dynamic>>[];

  for (var i = 0; i < 56; i++) {
    final worker = workers[i % workers.length];
    final taskEnd = end - 18 * min - i * 22 * min;
    final rounds = (i % 4 == 0) ? 3 : ((i % 3 == 0) ? 2 : 1);
    final totalDur = (16 + (i % 5) * 11) * min;
    final taskStart = taskEnd - totalDur;
    final stepDur = totalDur ~/ rounds;
    final status = i == 1
        ? 'cancelled'
        : i == 6
        ? 'failed'
        : 'done';
    for (var r = 0; r < rounds; r++) {
      final rs = taskStart + r * stepDur;
      final re = (r == rounds - 1) ? taskEnd : (rs + stepDur - 2 * min);
      segments.add({
        'id': 'bseg-$i-$r',
        'sessionId': worker,
        'taskId': 'bt-$i',
        'taskCode': 'T${200 + i}',
        'title': sampleTitles[i % sampleTitles.length],
        'start': rs,
        'end': re,
        'open': false,
        'taskStatus': status,
      });
    }
  }

  for (var idx = 0; idx < runningSpecs.length; idx++) {
    final (sid, code, title, minsAgo, rounds, status) = runningSpecs[idx];
    final isPaused = status == 'paused';
    final rStart = end - minsAgo * min;
    final step = (minsAgo * min) ~/ rounds;
    for (var r = 0; r < rounds; r++) {
      final rs = rStart + r * step;
      final isLast = r == rounds - 1;
      final segOpen = isLast && !isPaused;
      segments.add({
        'id': 'brun-$idx-$r',
        'sessionId': sid,
        'taskId': 'brun-t-$idx',
        'taskCode': code,
        'title': title,
        'start': rs,
        'end': segOpen ? null : (isLast && isPaused ? end - 15 * min : rs + step - min),
        'open': segOpen,
        'taskStatus': status,
      });
    }
  }

  return {
    'schema': 1,
    'teamId': 'team-busy',
    'asOf': end,
    'revision': 180,
    'lastSeq': 520,
    'digest': 'sha256:busy',
    'from': start,
    'to': end,
    'earliest': start,
    'truncated': truncated,
    'members': members,
    'segments': segments,
    'links': const <Object?>[],
    'waits': const <Object?>[],
    'verifies': [
      {
        'id': 'vj-fail-busy',
        'name': '客户端窄屏与无障碍回归校验',
        'status': 'failed',
        'start': end - 145 * min,
        'end': end - 142 * min,
      },
      {
        'id': 'vj-pass-busy',
        'name': '执行内核与客户端增量回归',
        'status': 'passed',
        'start': end - 36 * min,
        'end': end - 32 * min,
      },
    ],
    'marks': [
      {'kind': 'batchMerged', 'ref': 'B148', 'title': '批次 B148 已合入', 'at': end - 31 * min},
    ],
  };
}

Map<String, dynamic> _emptyFlowJson() => {
  'schema': 1,
  'teamId': 'team-demo',
  'revision': 1,
  'lastSeq': 1,
  'asOf': DateTime.utc(2026, 12, 25, 6, 0).millisecondsSinceEpoch,
  'digest': 'sha256:demo',
  'complete': true,
  'gaps': [],
  'capabilities': {
    'requirements': true,
    'batches': true,
    'executionEvidence': true,
    'reviewVerdicts': true,
    'reworkChain': true,
    'retryAttempts': true,
    'stages': 'derived',
    'verifyMatch': 'integratingWindow',
    'explicitDependencies': false,
    'sharedWaits': false,
    'deliveryRecords': false,
    'decisions': 'locate',
  },
  'access': {'scope': 'team', 'hiddenCount': 0},
  'summary': {
    'openRequirements': 0,
    'executingMembers': 0,
    'queuedMembers': 0,
    'userPending': {'items': 0, 'targets': 0, 'unknownTargets': 0},
    'failures': 0,
    'attentionRequirements': 0,
    'unownedTasks': 0,
  },
  'members': [
    {
      'memberId': 's-lead',
      'name': '统筹',
      'agent': 'claude',
      'role': 'leader',
      'state': 'idle',
      'liveState': 'idle',
      'cli': 'idle',
      'executing': [],
      'queued': [],
      'assigned': [],
    },
  ],
  'requirements': [],
  'ended': {'count': 0, 'limit': 20, 'requirements': []},
  'unowned': {'count': 0, 'nodes': []},
  'dependencies': [],
  'waits': [],
  'deliveries': [],
};

Widget _wrapApp(
  Widget child, {
  Brightness brightness = Brightness.light,
  bool touch = false,
  bool disableAnimations = false,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, inner) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: disableAnimations),
    child: UiScale(
      touch: touch,
      // 這裡驗的是關閉织线時的清單；布面另見 team_weave_view_test.dart
      child: ViewPrefs(
        data: ViewPrefsData.defaults(touch: touch, weaveCloth: false),
        child: TapThemeScope(
          brightness: brightness,
          pack: null,
          child: FloatHost(
            child: Builder(
              builder: (context) => ColoredBox(color: TapTheme.colorsOf(context).bg, child: inner!),
            ),
          ),
        ),
      ),
    ),
  ),
  home: child,
);

void main() {
  test('淺色與深色主題下，等待橫幅與失敗驗證列的文字對比度皆高於 4.5:1', () {
    for (final (colors, dark) in [(TapColors.light, false), (TapColors.dark, true)]) {
      final waitBg = Color.alphaBlend(colors.warningSoft, colors.surface);
      expect(_contrastRatio(colors.fg, waitBg), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(colors.fg2, waitBg), greaterThanOrEqualTo(4.5));

      final failVerifyBg = Color.lerp(colors.surface, colors.destructive, dark ? 0.14 : 0.055)!;
      expect(_contrastRatio(colors.destructive, failVerifyBg), greaterThanOrEqualTo(4.5));

      final failTaskBg = Color.lerp(colors.surface, colors.destructive, dark ? 0.11 : 0.045)!;
      expect(_contrastRatio(colors.fg, failTaskBg), greaterThanOrEqualTo(4.5));
    }
  });

  testWidgets('按需求／按时间切換、兩輪間停下顯示「已停下 12 分钟」、勾號對齊、點選與鍵盤展開、手機左緣對齊', (tester) async {
    final fixedNow = DateTime.utc(2026, 12, 25, 6, 0);
    await withClock(Clock.fixed(fixedNow), () async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = FakeApi()
        ..answer = (_, path) {
          if (path.contains('/flow')) return _emptyFlowJson();
          return _todayTimelineJson(nowMs: fixedNow.millisecondsSinceEpoch);
        };
      final prefs = Prefs.memory();
      final flowCtrl = TeamFlowController(api: api, teamId: 'team-demo', supported: true);
      final timelineCtrl = TeamTimelineController(api: api, teamId: 'team-demo', supported: true);
      addTearDown(() {
        flowCtrl.dispose();
        timelineCtrl.dispose();
        prefs.dispose();
      });

      String? openedTask;
      String? openedSession;
      TimelineWait? openedWait;

      await tester.pumpWidget(
        _wrapApp(
          TeamFlowView(
            controller: flowCtrl,
            timeline: timelineCtrl,
            serverId: 'srv-a',
            visible: true,
            prefs: prefs,
            onOpenTask: (id) => openedTask = id,
            onOpenProcess: (sid, {taskId}) => openedSession = '$sid:$taskId',
            onOpenTimelineWait: (w) => openedWait = w,
          ),
          touch: true,
          disableAnimations: true,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.byKey(const ValueKey('team-flow-mode:byTime')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(const ValueKey('team-timeline-waiting-section')), findsOneWidget);
      expect(find.byKey(const ValueKey('team-timeline-running-section')), findsOneWidget);
      expect(find.byKey(const ValueKey('team-timeline-stream-section')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 兩輪間停下的進行中任務必須在「正在进行」區塊顯示「已停下 12 分钟」，且不出現在完成區塊。
      final runningSec = find.byKey(const ValueKey('team-timeline-running-section'));
      final streamSec = find.byKey(const ValueKey('team-timeline-stream-section'));
      expect(find.descendant(of: runningSec, matching: find.text('T107')), findsOneWidget);
      expect(find.descendant(of: runningSec, matching: find.text('已停下 12 分钟')), findsOneWidget);
      expect(find.descendant(of: streamSec, matching: find.text('T107')), findsNothing);
      expect(find.descendant(of: streamSec, matching: find.text('T106')), findsNothing);

      // 批次合入與驗證通過兩行的勾號圖示左緣與尺寸完全對齊，文字左緣也對齊。
      final markRow = find.byKey(
        ValueKey('timeline-mark:batchMerged:B153:${fixedNow.millisecondsSinceEpoch - 39 * 60000}'),
      );
      final verifyRow = find.byKey(const ValueKey('timeline-verify:vj-pass-1'));
      final markIconRect = tester.getRect(find.descendant(of: markRow, matching: find.byType(TapIconView)));
      final verifyIconRect = tester.getRect(find.descendant(of: verifyRow, matching: find.byType(TapIconView)));
      expect((markIconRect.left - verifyIconRect.left).abs(), lessThan(0.5));
      expect((markIconRect.width - verifyIconRect.width).abs(), lessThan(0.5));
      final markTextRect = tester.getRect(find.text('批次 B153 已合入'));
      final verifyTextRect = tester.getRect(find.textContaining('后端与客户端直接相关测试'));
      expect((markTextRect.left - verifyTextRect.left).abs(), lessThan(0.5));

      // 手機完成列：任務標題與次行（編號／用時）左緣一致，不掉到時間欄底下。
      final titleRect = tester.getRect(find.textContaining('新增团队时间线汇总只读接口'));
      final codeRect = tester.getRect(find.text('T103'));
      expect((codeRect.left - titleRect.left).abs(), lessThan(1.5));

      await tester.tap(find.byKey(const ValueKey('timeline-wait-open:w-open-1')));
      await tester.pump();
      expect(openedWait?.id, 'w-open-1');

      // 點選展開任務列：顯示派工、續派、回報及跳轉按鈕。
      await tester.tap(find.textContaining('新增团队时间线汇总只读接口'));
      await tester.pump();
      expect(find.text('派工'), findsOneWidget);
      expect(find.text('续派'), findsOneWidget);
      expect(find.text('回报'), findsOneWidget);

      await tester.tap(find.text('查看任务'));
      await tester.pump();
      expect(openedTask, 't-103');

      await tester.tap(find.text('查看对话过程'));
      await tester.pump();
      expect(openedSession, 's-fs:t-103');

      // 鍵盤 Enter 可收起／展開任務列。
      final taskTap = find.byKey(const ValueKey('timeline-task:run:s-fs:id:t-103'));
      final focusNode = tester
          .widget<Focus>(find.descendant(of: taskTap, matching: find.byType(Focus)).first)
          .focusNode!;
      focusNode.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.text('派工'), findsNothing);

      // 舊版內核隱藏切換。
      timelineCtrl.setSupported(false);
      await tester.pump();
      expect(find.byKey(const ValueKey('team-flow-mode-switch')), findsNothing);
    });
  });

  testWidgets('忙碌日時段收合保留失敗項、paused 顯示在「正在进行」灰點「已暂停 …」、cancelled 留在完成區、truncated 僅於為真時顯示、選單記憶', (tester) async {
    final fixedNow = DateTime.utc(2026, 12, 25, 17, 30);
    await withClock(Clock.fixed(fixedNow), () async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var truncatedFlag = false;
      final api = FakeApi()
        ..answer = (_, _) => _busyTimelineJson(nowMs: fixedNow.millisecondsSinceEpoch, truncated: truncatedFlag);
      final prefs = Prefs.memory();
      final ctrl = TeamTimelineController(api: api, teamId: 'team-busy', supported: true);
      addTearDown(() {
        ctrl.dispose();
        prefs.dispose();
      });

      String? openedVerifyId;
      await tester.pumpWidget(
        _wrapApp(
          SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: TeamTimelineView(
                controller: ctrl,
                visible: true,
                wide: true,
                prefs: prefs,
                serverId: 'srv-busy',
                onOpenVerify: (id) => openedVerifyId = id,
              ),
            ),
          ),
          disableAnimations: true,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // truncated 為 false 時（即使有 56 項已完成任務）絕不顯示截斷橫幅。
      expect(find.byKey(const ValueKey('team-timeline-truncated')), findsNothing);

      // paused 任務在「正在进行」顯示「已暂停 15 分钟」且不落入完成區；cancelled 顯示「已取消」；failed 任務與失敗驗證皆不被收合且可點「查看日志」。
      final runningSec = find.byKey(const ValueKey('team-timeline-running-section'));
      final streamSec = find.byKey(const ValueKey('team-timeline-stream-section'));
      expect(find.descendant(of: runningSec, matching: find.text('已暂停 15 分钟')), findsOneWidget);
      expect(find.descendant(of: streamSec, matching: find.textContaining('已暂停')), findsNothing);
      expect(find.descendant(of: streamSec, matching: find.text('已取消')), findsOneWidget);
      expect(find.textContaining('已结束 56 项'), findsOneWidget);
      expect(find.textContaining('展开本时段其余'), findsWidgets);
      expect(find.text('T206'), findsOneWidget);
      expect(find.byKey(const ValueKey('timeline-verify-log:vj-fail-busy')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('timeline-verify-log:vj-fail-busy')));
      await tester.pump();
      expect(openedVerifyId, 'vj-fail-busy');

      // 後端實際回傳 truncated: true 時才顯示截斷提示。
      truncatedFlag = true;
      await ctrl.load();
      await tester.pump();
      expect(find.byKey(const ValueKey('team-timeline-truncated')), findsOneWidget);

      // 成員篩選選單與時間範圍選單操作後寫入 Prefs 記憶。
      await tester.tap(find.bySemanticsLabel('筛选成员：所有成员'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      final memberItem = find.descendant(of: find.byKey(optionMenuKey), matching: find.bySemanticsLabel('全栈开发'));
      await tester.tapAt(tester.getCenter(memberItem));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(prefs.teamTimelineMember('team-busy', serverId: 'srv-busy'), 's-fs');

      await tester.tap(find.bySemanticsLabel('时间范围：近 24 小时'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      final rangeItem = find.descendant(of: find.byKey(optionMenuKey), matching: find.bySemanticsLabel('近 3 天'));
      await tester.tapAt(tester.getCenter(rangeItem));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(prefs.teamTimelineRange('team-busy', serverId: 'srv-busy'), '3d');
      expect(ctrl.range, TimelineRange.days3);
    });
  });

  testWidgets('離線與超過 60 秒未同步保留舊快照並顯示橫幅，自動重讀受 5 秒節流', (tester) async {
    var calls = 0;
    final api = FakeApi()
      ..answer = (_, _) {
        calls++;
        return _todayTimelineJson();
      };
    final ctrl = TeamTimelineController(
      api: api,
      teamId: 'team-sync',
      supported: true,
      debounce: const Duration(milliseconds: 300),
      minAutoInterval: const Duration(seconds: 5),
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrapApp(
        SingleChildScrollView(child: TeamTimelineView(controller: ctrl, visible: true, wide: true)),
        disableAnimations: true,
      ),
    );
    await tester.pump();
    expect(calls, 1);

    ctrl.noteTeam(revision: 50);
    await tester.pump(const Duration(milliseconds: 350));
    expect(calls, 2);

    for (var rev = 51; rev <= 55; rev++) {
      ctrl.noteTeam(revision: rev);
      await tester.pump(const Duration(milliseconds: 350));
    }
    expect(calls, 2);
    await tester.pump(const Duration(seconds: 4));
    expect(calls, 3);

    ctrl.noteLink(Link.offline);
    await tester.pump();
    expect(find.byKey(const ValueKey('team-timeline-status-banner')), findsOneWidget);
    expect(find.textContaining('连接已断开'), findsOneWidget);
  });

  final realDir = Platform.environment['TIMELINE_REAL_DIR'];
  if (realDir != null && realDir.isNotEmpty) {
    Future<void> captureReal(
      WidgetTester tester, {
      required String filename,
      required Size size,
      required bool touch,
      required DateTime fixedNow,
      required Map<String, dynamic> Function(int nowMs) builder,
      Future<void> Function(WidgetTester)? afterPump,
    }) async {
      await withClock(Clock.fixed(fixedNow), () async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final api = FakeApi()
          ..answer = (_, path) {
            if (path.contains('/flow')) return _emptyFlowJson();
            return builder(fixedNow.millisecondsSinceEpoch);
          };
        final prefs = Prefs.memory()..setTeamFlowMode('team-demo', 'byTime', serverId: 'srv-demo');
        final flowCtrl = TeamFlowController(api: api, teamId: 'team-demo', supported: true);
        final timelineCtrl = TeamTimelineController(api: api, teamId: 'team-demo', supported: true);
        final boundaryKey = GlobalKey();

        await tester.pumpWidget(
          _wrapApp(
            RepaintBoundary(
              key: boundaryKey,
              child: Builder(
                builder: (context) => ColoredBox(
                  color: TapTheme.colorsOf(context).bg,
                  child: TeamFlowView(
                    controller: flowCtrl,
                    timeline: timelineCtrl,
                    serverId: 'srv-demo',
                    visible: true,
                    prefs: prefs,
                    onOpenTask: (_) {},
                    onOpenProcess: (_, {taskId}) {},
                    onOpenTimelineWait: (_) {},
                    onOpenTimelineVerify: (_) {},
                  ),
                ),
              ),
            ),
            touch: touch,
            disableAnimations: true,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));
        if (afterPump != null) {
          await afterPump(tester);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 40));
        }

        final boundary = boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await tester.runAsync(() => boundary.toImage(pixelRatio: 2.0));
        final bytes = await tester.runAsync(() => image!.toByteData(format: ui.ImageByteFormat.png));
        image!.dispose();

        final dir = Directory(realDir);
        if (!dir.existsSync()) dir.createSync(recursive: true);
        File('$realDir/$filename').writeAsBytesSync(bytes!.buffer.asUint8List());

        await tester.pumpWidget(const SizedBox());
        flowCtrl.dispose();
        timelineCtrl.dispose();
        prefs.dispose();
      });
    }

    testWidgets('匯出真實畫面：今天（電腦淺色，展開一項任務）', (tester) async {
      await captureReal(
        tester,
        filename: 'real-today-desktop-light.png',
        size: const Size(1280, 860),
        touch: false,
        fixedNow: DateTime.utc(2026, 12, 25, 6, 0),
        builder: (now) => _todayTimelineJson(nowMs: now),
        afterPump: (t) async {
          await t.tap(find.textContaining('新增团队时间线汇总只读接口'));
        },
      );
    });

    testWidgets('匯出真實畫面：今天（手機淺色，展開一項任務）', (tester) async {
      await captureReal(
        tester,
        filename: 'real-today-phone-light.png',
        size: const Size(390, 844),
        touch: true,
        fixedNow: DateTime.utc(2026, 12, 25, 6, 0),
        builder: (now) => _todayTimelineJson(nowMs: now),
        afterPump: (t) async {
          await t.tap(find.textContaining('新增团队时间线汇总只读接口'));
        },
      );
    });

    testWidgets('匯出真實畫面：忙碌日（電腦淺色）', (tester) async {
      await captureReal(
        tester,
        filename: 'real-busy-desktop-light.png',
        size: const Size(1280, 860),
        touch: false,
        fixedNow: DateTime.utc(2026, 12, 25, 17, 30),
        builder: (now) => _busyTimelineJson(nowMs: now),
      );
    });

    testWidgets('匯出真實畫面：忙碌日（手機淺色）', (tester) async {
      await captureReal(
        tester,
        filename: 'real-busy-phone-light.png',
        size: const Size(390, 844),
        touch: true,
        fixedNow: DateTime.utc(2026, 12, 25, 17, 30),
        builder: (now) => _busyTimelineJson(nowMs: now),
      );
    });
  }
}
