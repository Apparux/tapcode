// 狀態列穩定性與收合測試：
// 1. 切回會話或重讀 git 狀態的空檔不應把分支閃成專案資料夾：只有確定不是倉庫才畫資料夾，頁面照 GitFeed.known 沿用上一次確定的。
// 2. 寬度不足時避免團隊頁分支名被擠佔：先照 StatusRow.foldOrder 收起右邊次要的
//    （本机、設備、插件收進「更多」，團隊的任務與驗證隱藏），分支至少留 8 個等寬字；截圖是手機 390 與電腦右側欄打開時的寬。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/git.dart';
import 'package:tap_code/logic/machine.dart';
import 'package:tap_code/pages/session/more_panel.dart';
import 'package:tap_code/pages/session/status_row.dart';
import 'package:tap_code/state/git_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;
import 'pages_fakes.dart' show PagesApi, PagesSpace;
import 'status_row_test.dart' show Harness, machine, repo, usage, windows, now;

const _shot = ValueKey('status-fold');
const _branch = 'team/status-row-fixes';

GitStatus _git(String branch, {int ahead = 0}) => GitStatus.fromJson({
  'repo': true,
  'branch': branch,
  'ahead': ahead,
  'behind': 0,
  'files': [
    {'path': 'app/lib/pages/session/status_row.dart', 'kind': 'modified', 'added': 120, 'removed': 40, 'binary': false},
  ],
  'truncated': false,
});

/// 團隊項目（team_live.dart 的 TeamStatusItems 三段）的替身：只要寬度與名稱。
Widget _pill(String text, {Color? color}) => Builder(
  builder: (context) => Semantics(
    label: text,
    excludeSemantics: true,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Text(text, style: TapText.sans(11.6, height: 16, color: color ?? TapTheme.colorsOf(context).fg2)),
    ),
  ),
);

/// 名稱那一格的寬（_BranchName 外面那一層 SizedBox）。
double _nameWidth(WidgetTester tester, String name) =>
    tester.getRect(find.ancestor(of: find.text(name), matching: find.byType(SizedBox)).first).width;

/// 8 個等寬字的寬（分支名稱的字級）。
double _eight(WidgetTester tester, String name) {
  final style = tester.widget<Text>(find.text(name)).style!;
  final painter = TextPainter(
    text: TextSpan(text: '00000000', style: style),
    textDirection: TextDirection.ltr,
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width;
}

/// 統籌會話頁的狀態列：分支、改動、團隊三段、更多、設備、插件、整体状况、本机、上下文。
Widget _row({
  required GitStatus? git,
  required List<Set<StatusPart>> folds,
  bool devices = true,
  String? projectName = 'Tap-Code',
  MachineSummary machine = machine,
  Key? key,
}) => Builder(
  key: key,
  builder: (context) => StatusRow(
    git: git,
    projectName: projectName,
    actions: !UiScale.mobileOf(context),
    // 手機上團隊只有「3/6」與琥珀點那一段（team_live.dart），另外兩段不畫。
    team: UiScale.mobileOf(context)
        ? (live: _pill('● 3/6 ●'), extra: const SizedBox.shrink(), pending: const SizedBox.shrink())
        : (
            live: _pill('● 3/6 活跃'),
            extra: _pill('任务 12/15 验证 1'),
            pending: _pill('2 待处理', color: TapTheme.colorsOf(context).warning),
          ),
    more: const StatusMoreInfo(files: true),
    devices: devices ? (machines: 2, summary: '2 台设备连接此会话') : null,
    plugins: devices ? (loaded: true, active: 3) : null,
    overview: OverviewInfo.session(agent: 'claude', windows: windows, model: 'Opus 5.5', costUsd: 6.02, now: now),
    machine: machine,
    contextDetail: usage,
    onFold: folds.add,
  ),
);

/// 電腦：1280×860、滑鼠操作；狀態列放在 [width] 寬（CSS 像素）的會話區底下，模擬右側欄打開時。
Widget _desktop(Widget row, {required double width, Brightness brightness = Brightness.light}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: false,
    child: TapThemeScope(
      brightness: brightness,
      child: DefaultTextStyle.merge(
        style: const TextStyle(fontFamily: testSans),
        child: child!,
      ),
    ),
  ),
  home: Builder(
    builder: (context) => ColoredBox(
      color: TapTheme.colorsOf(context).sessionBg,
      child: Align(
        alignment: Alignment.bottomLeft,
        child: RepaintBoundary(
          key: _shot,
          child: ColoredBox(
            color: TapTheme.colorsOf(context).sessionBg,
            child: SizedBox(
              width: width * desktopPx,
              child: Padding(padding: const EdgeInsets.fromLTRB(8, 0, 8, 6), child: row),
            ),
          ),
        ),
      ),
    ),
  ),
);

/// 手機：390×844，狀態列左右各留 6（.dock 的留白）。
Widget _phone(Widget row, {Brightness brightness = Brightness.light}) => wrap(
  Align(
    alignment: Alignment.bottomCenter,
    child: RepaintBoundary(
      key: _shot,
      child: Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Padding(padding: const EdgeInsets.fromLTRB(6, 0, 6, 6), child: row),
        ),
      ),
    ),
  ),
  brightness,
);

Future<void> _size(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  testWidgets('git 狀態從有到不知道再回來：分支那一格不變成資料夾；確定不是倉庫才畫資料夾', (tester) async {
    await _size(tester, const Size(390, 844));
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(git: repo), Brightness.light));
    expect(find.bySemanticsLabel('分支：main'), findsOneWidget);
    // 重新讀取的空檔（git 是 null）：兩個都不畫，不閃成資料夾。
    await tester.pumpWidget(wrap(h.build(git: null), Brightness.light));
    expect(find.bySemanticsLabel(RegExp('^文件夹')), findsNothing);
    expect(find.bySemanticsLabel(RegExp('^分支')), findsNothing);
    // 沒有專案名稱、只有路徑時也一樣。
    await tester.pumpWidget(wrap(h.build(git: null, projectName: null, projectPath: '/srv/web-app'), Brightness.light));
    expect(find.bySemanticsLabel(RegExp('^文件夹')), findsNothing);
    await tester.pumpWidget(wrap(h.build(git: repo), Brightness.light));
    expect(find.bySemanticsLabel('分支：main'), findsOneWidget);
    // 讀到了、確定不是倉庫：才畫資料夾。
    await tester.pumpWidget(wrap(h.build(git: GitStatus.fromJson({'repo': false, 'files': []})), Brightness.light));
    expect(find.bySemanticsLabel('文件夹：web-app'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^分支')), findsNothing);
  });

  testWidgets('GitFeed 重建後先沿用上一次讀到的（同一台、同一個會話），別的會話與別台不沿用', (tester) async {
    final space = PagesSpace(PagesApi({}));
    final first = GitFeed(space, 's1')..settle({'repo': true, 'branch': 'main', 'files': <Object>[]});
    expect(first.known?['branch'], 'main');
    first.dispose();
    // 看不見再看到：新的一份還沒拿到推送（status 是 null），known 沿用上一次的，狀態列照樣畫分支。
    final again = GitFeed(space, 's1');
    expect(again.status, isNull);
    expect(again.known?['branch'], 'main');
    await tester.pumpWidget(wrap(Harness().build(git: GitStatus.fromJson(again.known!)), Brightness.light));
    expect(find.bySemanticsLabel('分支：main'), findsOneWidget);
    // 推送來了換上新的。
    again.settle({'repo': true, 'branch': 'dev', 'files': <Object>[]});
    expect(again.known?['branch'], 'dev');
    again.dispose();
    final other = GitFeed(space, 's2');
    expect(other.known, isNull);
    other.dispose();
    final elsewhere = GitFeed(PagesSpace(PagesApi({})), 's1');
    expect(elsewhere.known, isNull);
    elsewhere.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('電腦上會話區夠寬：什麼都不收，「更多」只有本來的', (tester) async {
    await _size(tester, const Size(1280, 860));
    final folds = <Set<StatusPart>>[];
    await tester.pumpWidget(_desktop(_row(git: _git(_branch), folds: folds), width: 1000));
    await tester.pump();
    await tester.pump();
    // 第一次排版一定回報一次（空的）。
    expect(folds, [isEmpty]);
    expect(find.bySemanticsLabel(RegExp('^本机')), findsOneWidget);
    expect(find.bySemanticsLabel('任务 12/15 验证 1'), findsOneWidget);
    expect(_nameWidth(tester, _branch), greaterThan(_eight(tester, _branch)));
  });

  for (final brightness in lightOnly) {
    testWidgets('電腦上右側欄打開（620 寬）：依序收起本机、設備、插件與團隊的任務，分支留 8 個字（${brightness.name}）', (tester) async {
      await _size(tester, const Size(1280, 860));
      final folds = <Set<StatusPart>>[];
      await tester.pumpWidget(
        _desktop(
          _row(git: _git(_branch), folds: folds),
          width: 620,
          brightness: brightness,
        ),
      );
      await tester.pump();
      await tester.pump();
      // 收的是 foldOrder 的前幾個，照順序。
      final folded = folds.last;
      final order = StatusRow.foldOrder.takeWhile(folded.contains).toSet();
      expect(order, folded);
      expect(folded, containsAll([StatusPart.machine, StatusPart.devices, StatusPart.plugins]));
      expect(find.bySemanticsLabel(RegExp('^本机')), findsNothing);
      expect(find.bySemanticsLabel(RegExp('台设备连接此会话')), findsNothing);
      expect(find.bySemanticsLabel(RegExp('^插件')), findsNothing);
      // 收進「更多」，名稱寫出來；整体状况、上下文、團隊的活躍人數與待處理不收。
      expect(find.bySemanticsLabel(RegExp('^更多状态：文件.*设备.*插件.*本机')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^整体状况')), findsOneWidget);
      expect(find.bySemanticsLabel('上下文已用 0%，查看详情'), findsOneWidget);
      expect(find.bySemanticsLabel('● 3/6 活跃'), findsOneWidget);
      expect(find.bySemanticsLabel('2 待处理'), findsOneWidget);
      // 團隊的任務與驗證排在收合順序最後：620 寬時也收起（右側欄「团队」看得到）。
      expect(folded, contains(StatusPart.team));
      expect(find.bySemanticsLabel('任务 12/15 验证 1'), findsNothing);
      // 分支名稱至少 8 個等寬字（放不下的照樣左右滑）。
      expect(_nameWidth(tester, _branch), greaterThanOrEqualTo(_eight(tester, _branch) - 0.5));
      await expectLater(find.byKey(_shot), matchesGoldenFile('goldens/status_row_fold_desktop_${brightness.name}.png'));
      // 放寬回來：收起的回到原位。
      await tester.pumpWidget(
        _desktop(
          _row(git: _git(_branch), folds: folds),
          width: 1000,
          brightness: brightness,
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(folds.last, isEmpty);
      expect(find.bySemanticsLabel(RegExp('^本机')), findsOneWidget);
    });
  }

  for (final brightness in lightOnly) {
    testWidgets('手機 390：團隊頁的長分支名稱仍看得到，本机收進「更多」（${brightness.name}）', (tester) async {
      await _size(tester, const Size(390, 844));
      final folds = <Set<StatusPart>>[];
      await tester.pumpWidget(
        _phone(
          _row(git: _git(_branch), folds: folds, devices: false),
          brightness: brightness,
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(folds.last, {StatusPart.machine});
      expect(find.bySemanticsLabel(RegExp('^本机')), findsNothing);
      expect(find.bySemanticsLabel(RegExp('^更多状态：.*本机')), findsOneWidget);
      expect(_nameWidth(tester, _branch), greaterThanOrEqualTo(_eight(tester, _branch) - 0.5));
      // 右邊剩下的貼著右緣，不被切掉。
      expect(tester.getTopRight(find.bySemanticsLabel('上下文已用 0%，查看详情')).dx, closeTo(390 - 8, 0.5));
      await expectLater(find.byKey(_shot), matchesGoldenFile('goldens/status_row_fold_phone_${brightness.name}.png'));
    });
  }

  testWidgets('放得下時不收：一般會話的手機狀態列（402 寬、分支 main）什麼都在原位', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrap(Harness().build(git: repo), Brightness.light));
    await tester.pump();
    await tester.pump();
    expect(find.bySemanticsLabel(RegExp('^本机')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^更多状态：')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^更多状态：.*本机')), findsNothing);
  });

  testWidgets('「更多」裡收進來的本机：一列寫 CPU 與內存，點進去是原本的內容，左上返回', (tester) async {
    await _size(tester, const Size(1280, 860));
    final missing = <String>[];
    var closed = 0;
    await tester.pumpWidget(
      _desktop(
        SizedBox(
          width: 320,
          child: MorePanel(
            devices: const [],
            self: null,
            mine: true,
            onSwitch: () {},
            onKick: (_) {},
            onClose: () => closed++,
            onMissing: missing.add,
            machine: (
              label: '本机',
              machine: const MachineSummary(at: 1, cores: 4, cpu: 26, memory: (total: 100, used: 52)),
              onDetail: () => missing.add('各会话的占用'),
            ),
          ),
        ),
        width: 400,
      ),
    );
    expect(find.text('CPU 26% · 内存 52%'), findsOneWidget);
    await tester.tap(find.text('本机'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('更多'), findsOneWidget);
    expect(find.text('各会话的占用'), findsOneWidget);
    await tester.tap(find.text('各会话的占用'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(missing, ['各会话的占用']);
    expect(closed, 1);
  });

  testWidgets('上下文的資料（ContextDetail）沒有時照舊不畫，收合不受影響', (tester) async {
    await _size(tester, const Size(390, 844));
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(git: _git(_branch), contextDetail: null), Brightness.light));
    await tester.pump();
    expect(find.bySemanticsLabel(RegExp('^上下文')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('收起的項目不進 Tab 焦點順序；放回原位後照常可以聚焦', (tester) async {
    await _size(tester, const Size(1280, 860));
    final folds = <Set<StatusPart>>[];
    Finder machineButton() => find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_MachineButton');
    bool excluded() => tester
        .widget<ExcludeFocus>(find.ancestor(of: machineButton(), matching: find.byType(ExcludeFocus)).first)
        .excluding;
    await tester.pumpWidget(_desktop(_row(git: _git(_branch), folds: folds), width: 620));
    await tester.pump();
    await tester.pump();
    expect(folds.last, contains(StatusPart.machine));
    expect(excluded(), isTrue);
    // 一路按 Tab：焦點不會落在看不見的本机鈕裡。
    for (var i = 0; i < 16; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final focused = FocusManager.instance.primaryFocus?.context;
      if (focused == null) continue;
      expect(
        find.descendant(of: machineButton(), matching: find.byElementPredicate((element) => element == focused)),
        findsNothing,
      );
    }
    await tester.pumpWidget(_desktop(_row(git: _git(_branch), folds: folds), width: 1000));
    await tester.pump();
    await tester.pump();
    expect(folds.last, isEmpty);
    expect(excluded(), isFalse);
  });

  testWidgets('分支領先 main 時，領先數不吃掉分支名稱的 8 個字', (tester) async {
    await _size(tester, const Size(1280, 860));
    final folds = <Set<StatusPart>>[];
    await tester.pumpWidget(_desktop(_row(git: _git(_branch, ahead: 12), folds: folds), width: 620));
    await tester.pump();
    await tester.pump();
    expect(find.text('↑12'), findsOneWidget);
    expect(_nameWidth(tester, _branch), greaterThanOrEqualTo(_eight(tester, _branch) - 0.5));
  });

  testWidgets('狀態列整個重建（換了外層）後一定回報一次：放得下時頁面收到空集合，「更多」不會多列', (tester) async {
    await _size(tester, const Size(1280, 860));
    final folds = <Set<StatusPart>>[];
    await tester.pumpWidget(_desktop(_row(git: _git(_branch), folds: folds, key: const ValueKey('a')), width: 620));
    await tester.pump();
    await tester.pump();
    expect(folds.last, isNotEmpty);
    final before = folds.length;
    // 換一個 key：StatusRow 與它的狀態整個重來（離開直接鍵入時拿掉 PullUp 也是這樣）。
    await tester.pumpWidget(_desktop(_row(git: _git(_branch), folds: folds, key: const ValueKey('b')), width: 1000));
    await tester.pump();
    await tester.pump();
    expect(folds.length, greaterThan(before));
    expect(folds.last, isEmpty);
  });

  testWidgets('邊界寬度有遲滯：已收起的本机要多出 8 才放回去，數字位數一變不會反覆收起又出現', (tester) async {
    await _size(tester, const Size(1280, 860));
    var serial = 0;
    // 每次換新的 key（沒有上一次的記憶），找出剛好什麼都不收的最窄寬度。
    Future<Set<StatusPart>> fresh(double width, {List<Set<StatusPart>>? into}) async {
      final folds = into ?? <Set<StatusPart>>[];
      await tester.pumpWidget(
        _desktop(
          _row(git: _git(_branch), folds: folds, devices: false, key: ValueKey(serial++)),
          width: width,
        ),
      );
      await tester.pump();
      await tester.pump();
      return folds.isEmpty ? const {} : folds.last;
    }

    // 從確定放得下的寬度往下找。
    var edge = 900.0;
    expect(await fresh(edge), isEmpty);
    while ((await fresh(edge)).isEmpty) {
      edge -= 1;
    }
    // edge 是會收起本机的最寬寬度；edge + 1 剛好全部放得下。
    final folds = <Set<StatusPart>>[];
    expect(await fresh(edge, into: folds), {StatusPart.machine});
    Future<void> resize(double width) async {
      await tester.pumpWidget(
        _desktop(
          _row(git: _git(_branch), folds: folds, devices: false, key: ValueKey(serial)),
          width: width,
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    serial--;
    // 同一格（同一個 key）：多 3 還不夠放回去。
    await resize(edge + 3);
    expect(folds.last, {StatusPart.machine});
    // 多出 8 以上才放回去。
    await resize(edge + 12);
    expect(folds.last, isEmpty);
    // 再窄回 edge + 1（不收也放得下）：已經放回去的不再收。
    await resize(edge + 1);
    expect(folds.last, isEmpty);
  });

  testWidgets('窄手機（320）有「更多」時：先收本机，仍放不下才縮分支；不溢出、不疊到改動數，右邊不被切掉', (tester) async {
    await _size(tester, const Size(320, 874));
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(git: repo, direct: true, size: (cols: 120, rows: 49)), Brightness.light));
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(h.folds.last, {StatusPart.machine});
    expect(find.bySemanticsLabel(RegExp('^更多状态：.*本机')), findsOneWidget);
    final chip = tester.getRect(find.bySemanticsLabel('分支：main'));
    final changes = tester.getRect(find.bySemanticsLabel(RegExp('^改动')));
    expect(chip.width, greaterThanOrEqualTo(27 - 0.01));
    expect(changes.left - chip.right, moreOrLessEquals(8, epsilon: 0.01));
    expect(tester.getTopRight(find.bySemanticsLabel('上下文已用 0%，查看详情')).dx, closeTo(320 - 8, 0.5));
  });

  testWidgets('沒接 onFold 的頁面不收（收起的放不進「更多」的小框）', (tester) async {
    await _size(tester, const Size(1280, 860));
    Widget row({ValueChanged<Set<StatusPart>>? onFold, required Key key}) => Builder(
      key: key,
      builder: (context) => StatusRow(
        git: _git(_branch),
        projectName: 'Tap-Code',
        actions: true,
        more: const StatusMoreInfo(files: true),
        devices: (machines: 2, summary: '2 台设备连接此会话'),
        plugins: (loaded: true, active: 3),
        machine: machine,
        contextDetail: usage,
        onFold: onFold,
      ),
    );
    // 接了 onFold：這個寬度要收。
    final folds = <Set<StatusPart>>[];
    await tester.pumpWidget(_desktop(row(onFold: folds.add, key: const ValueKey('with')), width: 480));
    await tester.pump();
    await tester.pump();
    expect(folds.last, isNotEmpty);
    // 沒接：都留著，只縮分支。
    await tester.pumpWidget(_desktop(row(key: const ValueKey('without')), width: 480));
    await tester.pump();
    await tester.pump();
    expect(find.bySemanticsLabel(RegExp('^本机')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('台设备连接此会话')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^插件')), findsOneWidget);
  });
}
