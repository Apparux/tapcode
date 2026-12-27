// 會話底部的狀態列：左邊分支或資料夾與改動、右邊更多、整体状况、本机與上下文圈的名稱（網頁端的 aria-label）、
// 點了叫對的回呼、輸入在另一台時左邊與上下文圈點不到、分支名稱放不下時左右滑，以及截圖（淺色、深色，390 寬：
// 402 寬的手機左右各留 6）。資料照網頁端量的參考（分支 main、
// +3 −1、1 台設備、3 個插件、CPU 77% 記憶體 66%、上下文 0%）；額度圈另外截一張有資料的（five_hour 37%、
// seven_day 12%、seven_day_opus 30%，跟網頁端注入同一份額度時量到的一樣）。
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/context_detail.dart';
import 'package:tap_code/logic/git.dart';
import 'package:tap_code/logic/limits.dart';
import 'package:tap_code/logic/machine.dart';
import 'package:tap_code/pages/session/status_row.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/ui_scale.dart';

import 'golden_tones.dart';
import 'login_test.dart' show phone, wrap;

/// 測試後端那個專案的 git 狀態（改了 src/login.ts、新增 src/token.ts）。
final repo = GitStatus.fromJson({
  'repo': true,
  'branch': 'main',
  'ahead': 0,
  'behind': 0,
  'files': [
    {'path': 'src/login.ts', 'kind': 'modified', 'added': 2, 'removed': 1, 'binary': false},
    {'path': 'src/token.ts', 'kind': 'untracked', 'added': 1, 'removed': 0, 'binary': false},
  ],
  'truncated': false,
  'head': '8fcee0d98a754dcbf4f9650aca74a0c316912968',
});

const more = StatusMoreInfo(actions: true, devices: 1, plugins: (loaded: true, active: 3));
const machine = MachineSummary(at: 1, cores: 4, cpu: 77, memory: (total: 100, used: 66));
const usage = ContextDetail(percent: 0, tokens: 900, window: 200000);

/// 網頁端量額度圈時注入的那一份（status-quota-*.txt）：現在之後 2 小時 10 分重置的 5 小時、本週與 Opus 的本週。
const now = 1794363000000;
const seconds = now ~/ 1000;
final windows = [
  const Pace(agent: 'claude', kind: 'five_hour', usedPercent: 37, resetsAt: seconds + 7800, lasts: true, at: now),
  const Pace(agent: 'claude', kind: 'seven_day', usedPercent: 12, resetsAt: seconds + 259200, lasts: true, at: now),
  const Pace(
    agent: 'claude',
    kind: 'seven_day_opus',
    usedPercent: 30,
    resetsAt: seconds + 259200,
    lasts: true,
    at: now,
  ),
];

/// 截圖的那一塊。
const shot = ValueKey('status-shot');

class Harness {
  final taps = <String>[];

  /// 每次收合回報的集合（StatusRow.onFold；會話頁會接，沒接的頁面不收）。
  final folds = <Set<StatusPart>>[];

  Widget build({
    GitStatus? git,
    String? projectName = 'web-app',
    String? projectPath,
    bool actions = false,
    StatusMoreInfo? more = more,
    ({bool loaded, int active})? plugins,
    OverviewInfo? overview = const OverviewInfo(costUsd: 0.33),
    MachineSummary? machine = machine,
    ContextDetail? contextDetail = usage,
    bool away = false,
    bool still = false,
    bool direct = false,
    ({int cols, int rows})? size,
  }) => Align(
    alignment: Alignment.bottomCenter,
    // 截圖只截狀態列這一塊（上面 2 是它自己的 margin-top，下面 6 是 .dock 的留白），底色照主題。
    child: RepaintBoundary(
      key: shot,
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: still),
          child: ColoredBox(
            color: TapTheme.colorsOf(context).bg,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
              child: StatusRow(
                git: git,
                projectName: projectName,
                projectPath: projectPath,
                actions: actions,
                more: more,
                plugins: plugins,
                overview: overview,
                machine: machine,
                contextDetail: contextDetail,
                away: away,
                direct: direct,
                size: size,
                onLeaveDirect: () => taps.add('leave'),
                onFolder: () => taps.add('folder'),
                onBranch: () => taps.add('branch'),
                onChanges: () => taps.add('changes'),
                onActions: () => taps.add('actions'),
                onPlugins: () => taps.add('plugins'),
                onMore: () => taps.add('more'),
                onOverview: () => taps.add('overview'),
                onMachine: () => taps.add('machine'),
                onContext: () => taps.add('context'),
                onFold: folds.add,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('狀態列（${brightness.name}）：分支、改動、更多、整体状况、本机、上下文；有額度時的額度圈', (tester) async {
      await phone(tester);
      final h = Harness();
      await tester.pumpWidget(wrap(h.build(git: repo), brightness));
      await tester.pumpAndSettle();
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/status_row_${brightness.name}.png'));
      final quota = OverviewInfo.session(agent: 'claude', windows: windows, model: 'Opus 5.5', costUsd: 6.02, now: now);
      await tester.pumpWidget(wrap(h.build(git: repo, overview: quota), brightness));
      await tester.pumpAndSettle();
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/status_row_quota_${brightness.name}.png'));
    });
  }

  testWidgets('每一顆的名稱照網頁端寫，點了叫對的回呼', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(git: repo), Brightness.light));
    const labels = {
      '分支：main': 'branch',
      '改动：新增 3 行、删除 1 行': 'changes',
      '更多状态：项目动作，1 台设备，3 个插件启用中': 'more',
      r'整体状况：今天 $0.33，点击查看详情': 'overview',
      '本机：CPU 77% · 内存 66%，点击查看详情': 'machine',
      '上下文已用 0%，查看详情': 'context',
    };
    for (final MapEntry(key: label, value: tap) in labels.entries) {
      await tester.tap(find.bySemanticsLabel(label));
      expect(h.taps.last, tap, reason: label);
    }
    expect(h.taps, labels.values.toList());
    // 倉庫裡左下角固定是分支，不放資料夾（資料夾名稱已經在頂欄）。
    expect(find.bySemanticsLabel('文件夹：web-app'), findsNothing);
    expect(find.text('+3'), findsOneWidget);
    expect(find.text('−1'), findsOneWidget);
  });

  testWidgets('不是倉庫時保留資料夾，沒有改動時不在分支旁顯示檔案', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(git: GitStatus.fromJson({'repo': false, 'files': []})), Brightness.light));
    expect(find.bySemanticsLabel('文件夹：web-app'), findsOneWidget);
    expect(find.text('文件'), findsNothing);
    await tester.tap(find.bySemanticsLabel('文件夹：web-app'));
    expect(h.taps, ['folder']);
    // 沒有專案名稱時取路徑的最後一段。
    await tester.pumpWidget(
      wrap(
        h.build(
          git: GitStatus.fromJson({'repo': false, 'files': []}),
          projectName: null,
          projectPath: '/srv/work/web-app/',
        ),
        Brightness.light,
      ),
    );
    expect(find.bySemanticsLabel('文件夹：web-app'), findsOneWidget);
    // 還沒讀到 git 狀態（不知道是不是倉庫）：不畫資料夾，免得切回會話時分支閃成資料夾。
    await tester.pumpWidget(wrap(h.build(projectName: null, projectPath: '/srv/work/web-app/'), Brightness.light));
    expect(find.bySemanticsLabel(RegExp('^文件夹')), findsNothing);
    // 沒有資料夾或改動時，把位置留給其他狀態。
    await tester.pumpWidget(wrap(h.build(projectName: null), Brightness.light));
    expect(find.bySemanticsLabel(RegExp('^文件夹')), findsNothing);
    expect(find.bySemanticsLabel(RegExp('^改动')), findsNothing);
  });

  testWidgets('游離 HEAD、領先落後、合併停在一半：名稱寫出來，數字照網頁端', (tester) async {
    await phone(tester);
    final h = Harness();
    final detached = GitStatus.fromJson({
      'repo': true,
      'head': '8fcee0d98a754dcbf4f9650aca74a0c316912968',
      'ahead': 2,
      'behind': 1,
      'files': [
        {'path': 'a.ts', 'kind': 'conflicted', 'added': 1200, 'removed': 0, 'binary': false},
      ],
      'truncated': false,
    });
    await tester.pumpWidget(wrap(h.build(git: detached), Brightness.light));
    expect(find.bySemanticsLabel('游离 HEAD：8fcee0d，领先 2，落后 1'), findsOneWidget);
    expect(find.text('↑2'), findsOneWidget);
    expect(find.text('↓1'), findsOneWidget);
    // 只有新增：一行「+1.2k」，沒有刪除那一行。
    expect(find.text('+1.2k'), findsOneWidget);
    expect(find.textContaining('−'), findsNothing);
    final merging = GitStatus.fromJson({
      'repo': true,
      'branch': 'main',
      'ahead': 0,
      'behind': 0,
      'files': [],
      'truncated': false,
      'operation': {'kind': 'merge', 'subject': 'feature'},
    });
    await tester.pumpWidget(wrap(h.build(git: merging), Brightness.light));
    expect(find.bySemanticsLabel('分支：main，有进行中的合并或变基'), findsOneWidget);
  });

  testWidgets('輸入在另一台：分支、改動與上下文保持唯讀可查，寫入操作（项目动作、插件）變灰鎖定', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(
      wrap(
        h.build(git: repo, away: true, actions: true, plugins: (loaded: true, active: 3), more: null, machine: null),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    // 寫入操作（项目动作、插件）變灰鎖定、點不到且讀屏略過。
    expect(find.bySemanticsLabel('项目动作'), findsNothing);
    expect(find.bySemanticsLabel('插件：3 个启用中'), findsNothing);
    await tester.tap(find.text('动作'), warnIfMissed: false);
    expect(h.taps, isEmpty);
    final faded = tester.widgetList<AnimatedOpacity>(find.byType(AnimatedOpacity)).map((item) => item.opacity);
    expect(faded, [0.32, 0.32]);
    // 唯讀查看項（分支、改動、整体状况、上下文）無需搶權即可點開。
    await tester.tap(find.bySemanticsLabel('分支：main'));
    await tester.tap(find.bySemanticsLabel('改动：新增 3 行、删除 1 行'));
    await tester.tap(find.bySemanticsLabel(r'整体状况：今天 $0.33，点击查看详情'));
    await tester.tap(find.bySemanticsLabel('上下文已用 0%，查看详情'));
    expect(h.taps, ['branch', 'changes', 'overview', 'context']);
    // 預設手機狀態列（含更多、本机）在 away 態下各唯讀入口同樣照常可點。
    h.taps.clear();
    await tester.pumpWidget(wrap(h.build(git: repo, away: true), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多状态：项目动作，1 台设备，3 个插件启用中'));
    await tester.tap(find.bySemanticsLabel('本机：CPU 77% · 内存 66%，点击查看详情'));
    expect(h.taps, ['more', 'machine']);
  });

  testWidgets('沒有的不畫：沒有額度與花費、還沒量到本機、沒有上下文、「更多」裡什麼都沒有', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(
      wrap(
        h.build(
          git: repo,
          more: const StatusMoreInfo(),
          overview: const OverviewInfo(),
          machine: const MachineSummary(at: 1, cpu: 3),
          contextDetail: null,
        ),
        Brightness.light,
      ),
    );
    expect(find.bySemanticsLabel(RegExp('^更多状态')), findsNothing);
    expect(find.bySemanticsLabel(RegExp('^整体状况')), findsNothing);
    expect(find.bySemanticsLabel(RegExp('^本机')), findsNothing);
    expect(find.bySemanticsLabel(RegExp('^上下文')), findsNothing);
    expect(find.bySemanticsLabel('分支：main'), findsOneWidget);
    // 有會話在等你、在工作：沒有額度也畫，名稱先寫要緊的。
    await tester.pumpWidget(
      wrap(h.build(git: repo, overview: const OverviewInfo(working: 2, waiting: 1)), Brightness.light),
    );
    final overview = find.bySemanticsLabel('整体状况：1 个等你 · 2 个在工作，点击查看详情');
    expect(overview, findsOneWidget);
    // 沒有額度圈與數字時畫圖示，不是只剩角上的點。
    expect(find.descendant(of: overview, matching: find.byType(TapIconView)), findsOneWidget);
    // 開發伺服器在跑：「更多」的名稱先寫它。
    await tester.pumpWidget(
      wrap(
        h.build(
          git: repo,
          more: const StatusMoreInfo(ports: [5173, 3000], actions: true),
        ),
        Brightness.light,
      ),
    );
    expect(find.bySemanticsLabel('更多状态：开发服务器 :5173、:3000，项目动作'), findsOneWidget);
    await tester.pumpWidget(wrap(h.build(git: repo, more: const StatusMoreInfo(hidden: 5173)), Brightness.light));
    expect(find.bySemanticsLabel('更多状态：预览已收起（:5173）'), findsOneWidget);
  });

  testWidgets('額度圈的名稱跟網頁端注入同一份額度時一樣；只有一個時間窗時一行數字、整顆換色', (tester) async {
    await phone(tester);
    final h = Harness();
    final quota = OverviewInfo.session(agent: 'claude', windows: windows, model: 'Opus 5.5', costUsd: 6.02, now: now);
    await tester.pumpWidget(wrap(h.build(git: repo, overview: quota), Brightness.light));
    expect(
      find.bySemanticsLabel(r'整体状况：5 小时额度 37%（2 小时 10 分后重置） · 本周额度 12% · 本周 Opus 额度 30% · 今天 $6.02，点击查看详情'),
      findsOneWidget,
    );
    // 上面 5 小時、下面 Opus 的本週（用得比整個方案的本週多）。
    expect(find.text('37%'), findsOneWidget);
    expect(find.text('30%'), findsOneWidget);
    expect(find.text('12%'), findsNothing);
    final single = OverviewInfo.session(
      agent: 'claude',
      windows: [
        const Pace(
          agent: 'claude',
          kind: 'seven_day',
          usedPercent: 91,
          resetsAt: seconds + 86400,
          lasts: true,
          at: now,
        ),
      ],
      costUsd: 6.06,
      now: now,
    );
    await tester.pumpWidget(wrap(h.build(git: repo, overview: single), Brightness.light));
    expect(find.bySemanticsLabel(r'整体状况：本周额度 91%（1 天 0 小时后重置） · 今天 $6.06，点击查看详情'), findsOneWidget);
    final text = tester.widget<Text>(find.text('91%'));
    final c = TapColors.light;
    expect(text.style?.color, isNot(c.mutedFg));
    // 別的 CLI 的額度不算在這個會話裡；statusLine 超過一小時不算數。
    final codex = OverviewInfo.session(agent: 'codex', windows: windows, now: now);
    expect(codex.shown, isEmpty);
    final stale = OverviewInfo.session(
      agent: 'codex',
      windows: const [],
      line: {
        'at': now - 3600000,
        'rate_limits': {
          'primary': {'used_percentage': 50},
        },
      },
      now: now,
    );
    expect(stale.shown, isEmpty);
    final fresh = OverviewInfo.session(
      agent: 'codex',
      windows: const [],
      line: {
        'at': now - 60000,
        'rate_limits': {
          'primary': {'used_percentage': 50},
        },
      },
      now: now,
    );
    expect(fresh.shown.map((limit) => limit.kind).toList(), ['primary']);
  });

  testWidgets('分支名稱放不下：切在左邊那組裡、右邊不讓，左右慢慢滑；減少動態效果時不滑', (tester) async {
    await phone(tester);
    final long = GitStatus.fromJson({
      'repo': true,
      'branch': 'feature/login-page-redesign-with-a-very-long-name',
      'ahead': 0,
      'behind': 0,
      'files': [],
      'truncated': false,
    });
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(git: long), Brightness.light));
    await tester.pump();
    final name = find.text('feature/login-page-redesign-with-a-very-long-name');
    final right = tester.getTopLeft(find.bySemanticsLabel('上下文已用 0%，查看详情')).dx;
    // 右邊那組不讓：上下文圈仍貼著右邊（402 − 6 − 2 − 寬）。
    expect(tester.getTopRight(find.bySemanticsLabel('上下文已用 0%，查看详情')).dx, closeTo(394, 0.5));
    double shift() => tester
        .widget<Transform>(find.ancestor(of: name, matching: find.byType(Transform)).first)
        .transform
        .getTranslation()
        .x;
    expect(shift(), 0);
    // 一開始停一下（一輪的 15%），之後往左滑；右邊不跟著動。
    await tester.pump(const Duration(milliseconds: 2400));
    expect(shift(), lessThan(0));
    expect(tester.getTopLeft(find.bySemanticsLabel('上下文已用 0%，查看详情')).dx, right);
    await tester.pumpWidget(wrap(h.build(git: long, still: true), Brightness.light));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 2400));
    expect(shift(), 0);
    await tester.pumpWidget(const SizedBox());
  });

  // 手機 402 寬、直接鍵入時最左邊多一顆「直接键入」（終端畫面再加上尺寸）：先把「本机」收進「更多」，分支「main」
  // 完整顯示。
  for (final brightness in lightOnly) {
    testWidgets('直接鍵入時放不下：先把本机收進「更多」，分支 main 照原樣（${brightness.name}）', (tester) async {
      await phone(tester);
      final h = Harness();
      await tester.pumpWidget(wrap(h.build(git: repo, direct: true, size: (cols: 120, rows: 49)), brightness));
      await tester.pump();
      await tester.pump();
      expect(tester.widget<Text>(find.text('main')).overflow, isNot(TextOverflow.ellipsis));
      expect(find.bySemanticsLabel(RegExp('^本机')), findsNothing);
      expect(find.bySemanticsLabel(RegExp('^更多状态：.*本机')), findsOneWidget);
      expect(tester.getTopRight(find.bySemanticsLabel('上下文已用 0%，查看详情')).dx, closeTo(394, 0.5));
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/status_row_direct_folded_${brightness.name}.png'));
      await tester.pumpWidget(const SizedBox());
    });
  }

  // 收不了（沒有「更多」可以放）時才縮分支：被擠得不到 2.5 個字寬，以前照樣左右滑，只看得到「ıai」這樣一小段；現在不滑，
  // 收成省略號（網頁端 marquee.ts 的 squeezed、git.css 的 data-squeezed）。
  for (final brightness in lightOnly) {
    testWidgets('直接鍵入時分支被擠得太窄：不滑，收成省略號；右邊照舊不讓（${brightness.name}）', (tester) async {
      // 沒有「更多」時右邊少 38（按鈕 30 加間隔 8）：364 寬跟以前 402 寬有「更多」時擠的程度一樣。
      tester.view.physicalSize = const Size(364, 874);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final h = Harness();
      await tester.pumpWidget(
        wrap(h.build(git: repo, direct: true, size: (cols: 120, rows: 49), more: null), brightness),
      );
      await tester.pump();
      final name = find.text('main');
      final text = tester.widget<Text>(name);
      expect(text.overflow, TextOverflow.ellipsis);
      // 那一格不到 2.5 個字寬（分支名稱 10.68 的字）。
      final box = tester.getRect(find.ancestor(of: name, matching: find.byType(SizedBox)).first);
      expect(box.width, lessThan(2.5 * 11.5 * 13 / 14));
      expect(find.ancestor(of: name, matching: find.byType(Transform)), findsNothing);
      // 過了一輪也不動；右邊那組照舊貼著右邊。
      await tester.pump(const Duration(seconds: 7));
      expect(tester.getRect(name).left, box.left);
      expect(tester.getTopRight(find.bySemanticsLabel('上下文已用 0%，查看详情')).dx, closeTo(356, 0.5));
      expect(find.bySemanticsLabel('返回输入框'), findsOneWidget);
      await expectLater(
        find.byKey(shot),
        matchesGoldenFile('goldens/status_row_direct_squeezed_${brightness.name}.png'),
      );
      // 不在直接鍵入：放得下，整個名稱照原樣（不截、不滑）。
      await tester.pumpWidget(wrap(h.build(git: repo, more: null), brightness));
      await tester.pump();
      expect(tester.widget<Text>(find.text('main')).overflow, isNot(TextOverflow.ellipsis));
      await tester.pumpWidget(const SizedBox());
    });
  }

  // 更窄的手機（375、360、320）直接鍵入、沒有「更多」可以收：分支那一顆擠到最窄只留圖示（27：左右 7 加圖示 13），名稱與小箭頭切掉，不疊到
  // 改動數上（以前在 375 寬時那一顆裡面溢出、小箭頭畫到改動數上）；再放不下切掉這一組後面的，右邊照舊。
  for (final width in [375.0, 360.0, 320.0]) {
    testWidgets('更窄的手機（$width）直接鍵入：分支那一顆只留圖示，不溢出、不疊到改動數', (tester) async {
      tester.view.physicalSize = Size(width, 874);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final h = Harness();
      // 沒有「更多」可以收（收得了時見上面的直接鍵入與 status_row_fold_test.dart）：只能縮分支。
      await tester.pumpWidget(
        wrap(h.build(git: repo, direct: true, size: (cols: 120, rows: 49), more: null), Brightness.light),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      final chip = tester.getRect(find.bySemanticsLabel('分支：main'));
      final changes = tester.getRect(find.bySemanticsLabel(RegExp('^改动')));
      expect(chip.width, greaterThanOrEqualTo(27 - 0.01));
      expect(changes.left - chip.right, moreOrLessEquals(8, epsilon: 0.01));
      expect(tester.getTopRight(find.bySemanticsLabel('上下文已用 0%，查看详情')).dx, closeTo(width - 8, 0.5));
      if (width == 360) {
        await expectLater(find.byKey(shot), matchesGoldenFile('goldens/status_row_direct_icon_light.png'));
      }
      await tester.pumpWidget(const SizedBox());
    });
  }

  // 網頁端是 `<button aria-pressed>`，不應標成開關（role="switch"）。
  testWidgets('直接鍵入時「返回输入框」的語意是按鈕，不是開關', (tester) async {
    await phone(tester);
    final semantics = tester.ensureSemantics();
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(git: repo, direct: true, size: (cols: 120, rows: 49)), Brightness.light));
    await tester.pump();
    final flags = tester.getSemantics(find.bySemanticsLabel('返回输入框')).flagsCollection;
    expect(flags.isButton, isTrue);
    expect(flags.isToggled, ui.Tristate.none);
    semantics.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('分支名稱最寬：手機版 12rem（192），電腦版 10rem（160 個 CSS 像素）', (tester) async {
    final long = GitStatus.fromJson({
      'repo': true,
      'branch': 'feature/login-page-redesign-with-a-very-long-name',
      'ahead': 0,
      'behind': 0,
      'files': [],
      'truncated': false,
    });
    Rect clip() => tester.getRect(
      find
          .ancestor(of: find.text('feature/login-page-redesign-with-a-very-long-name'), matching: find.byType(ClipRect))
          .first,
    );
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final h = Harness();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: h.build(git: long, still: true),
      ),
    );
    await tester.pump();
    expect(clip().width, moreOrLessEquals(160, epsilon: 0.05));
    await tester.pumpWidget(const SizedBox());
    await phone(tester);
    await tester.pumpWidget(
      wrap(h.build(git: long, still: true, more: null, overview: null, machine: null), Brightness.light),
    );
    await tester.pump();
    expect(clip().width, moreOrLessEquals(192, epsilon: 0.05));
    await tester.pumpWidget(const SizedBox());
  });

  test('一千以上寫成 1.2k；statusLine 超過一小時不算數', () {
    expect(compactCount(999), '999');
    expect(compactCount(1000), '1k');
    expect(compactCount(1234), '1.2k');
    expect(compactCount(9999), '10k');
    expect(compactCount(12345), '12k');
    expect(freshStatusLine({'at': now - 1000}, now), isNotNull);
    expect(freshStatusLine({'at': now - 3600000}, now), isNull);
    expect(freshStatusLine({'model': 'x'}, now), isNull);
    expect(freshStatusLine(null, now), isNull);
  });
}
