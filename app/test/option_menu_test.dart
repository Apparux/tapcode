// 選項選單（lib/ui/option_menu.dart）：打開、選、打勾、精簡、開關、動作、危險確認、滑桿、Esc 與方向鍵、不搶輸入框的
// 焦點；選單的位置與大小跟網頁端手機版量到的比（402×874、觸控，膠囊放在網頁端量到的同一個位置）；截圖（淺色、深色：
// 選單打開的樣子），只截手機畫面最下面的 420 高，跟網頁端用縮放 1 截的圖比。
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/agent_icon.dart';
import 'package:tap_code/ui/float_portal.dart';
import 'package:tap_code/ui/icons.dart';
import 'package:tap_code/ui/keyboard_bar.dart';
import 'package:tap_code/ui/option_menu.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show phone, wrap;

/// 截圖的那一塊：手機畫面最下面的 420 高。
const shot = ValueKey('option-menu-shot');
const stageHeight = 420.0;

/// 這一塊在手機畫面上從哪裡開始：網頁端量到的座標減掉它，就是這一塊裡的座標。
const stageTop = 874 - stageHeight;

/// 手機畫面最下面的一塊，自己帶 Overlay（選單浮在這一塊裡，截圖才截得到），底色照主題。
Widget stage(Brightness brightness, Widget child) => wrap(
  Align(
    alignment: Alignment.bottomCenter,
    child: RepaintBoundary(
      key: shot,
      child: Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: SizedBox(
            width: 402,
            height: stageHeight,
            child: Overlay.wrap(child: child),
          ),
        ),
      ),
    ),
  ),
  brightness,
);

/// 放在網頁端量到的位置（手機畫面上的座標）。
Widget at(double left, double top, Widget child) => Positioned(left: left, top: top - stageTop, child: child);

// 網頁端量到的膠囊位置（measure-menus.mjs，淺色、深色一樣）。
const sessionMode = Offset(46.5625, 806.078125);
const sessionModel = Offset(234.875, 804.375);
const draftProject = Offset(13, 755.796875);
const draftCli = Offset(118, 755.796875);
const draftEffort = Offset(247.875, 791.953125);

// Claude Code 的選項（web/src/cli/claude/options.ts、index.ts 的原文）。
const modes = [
  OptionItem(value: 'default', label: 'Manual', description: '改文件、执行命令前先问你'),
  OptionItem(value: 'acceptEdits', label: 'Accept edits', description: '直接改文件，其他操作仍会先问'),
  OptionItem(value: 'plan', label: 'Plan mode', description: '只读分析、写出计划，不改文件'),
  OptionItem(value: 'auto', label: 'Auto mode', description: '安全的操作自动执行，有风险的会拦下'),
];
const bypassWarning = '之后 Claude Code 改文件、执行命令都不再问你，包括删除文件。只在容器或虚拟机这类隔离环境里用。';
const bypass = OptionItem(
  value: 'bypassPermissions',
  label: 'Bypass permissions',
  description: '所有操作都不询问，只在隔离环境使用',
  danger: bypassWarning,
);
const models = [
  OptionItem(value: 'opus', label: 'Opus', description: '最新的 Opus，适合复杂推理', detail: '最新的 Opus，适合复杂推理'),
  OptionItem(value: 'sonnet', label: 'Sonnet', description: '最新的 Sonnet，适合日常编码', detail: '最新的 Sonnet，适合日常编码'),
  OptionItem(value: 'haiku', label: 'Haiku', description: '快速、省用量，适合简单任务', detail: '快速、省用量，适合简单任务'),
  OptionItem(value: 'fable', label: 'Fable', description: '适合最难、耗时最长的任务', detail: '适合最难、耗时最长的任务'),
  OptionItem(
    value: 'opusplan',
    label: 'Opus 规划 + Sonnet 执行',
    description: '计划模式用 Opus，执行时换 Sonnet',
    detail: '计划模式用 Opus，执行时换 Sonnet',
  ),
  OptionItem(value: 'default', label: '默认模型', description: '清除指定，回到账号的默认模型', detail: '清除指定，回到账号的默认模型'),
];
const levels = [
  OptionItem(value: 'low', label: 'Low', description: '快速往返、逐条看结果：构思、初稿、改名'),
  OptionItem(value: 'medium', label: 'Medium', description: 'Opus、Sonnet、Haiku 5.5 的默认'),
  OptionItem(value: 'high', label: 'High', description: '需要验证、可能有边界情况的工作'),
  OptionItem(value: 'xhigh', label: 'Extra high', description: '推理更深，用量更多'),
  OptionItem(value: 'max', label: 'Max', description: '难题放手让它想到底；容易想过头'),
];

/// 會話裡的思考強度（「Auto」放在滑桿外面）。
const sessionEfforts = [OptionItem(value: 'auto', label: 'Auto', description: '清除保存的强度，用这个模型的默认值'), ...levels];

/// 新会话頁的思考強度（「默认」放在滑桿外面）。
const draftEfforts = [
  OptionItem(value: 'auto', label: '默认', description: '照 Claude Code 的默认（Opus 5.5 是 Medium）'),
  ...levels,
];

/// Claude Code 的滑桿顏色（styles.css 的 [data-harness='claude'] --pixel-accent、--pixel-accent-strong）。
const claudeAccent = SliderAccent(color: Color(0xffd97757), strong: Color(0xffba5b3c));

final menu = find.byKey(optionMenuKey);

/// 跟用戶端一樣在導航外保留整個畫面的邊界，輸入區自己再避開狀態列與鍵盤。
Widget longModelMenu({required ValueChanged<String> onSelect, required Brightness brightness, int size = 13}) =>
    CupertinoApp(
      theme: CupertinoThemeData(brightness: brightness),
      builder: (context, child) => UiScale(
        touch: true,
        size: size,
        child: TapThemeScope(
          brightness: brightness,
          child: KeyboardBar(enabled: true, child: FloatHost(child: child!)),
        ),
      ),
      home: Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: SafeArea(
            child: Padding(
              padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const CupertinoTextField(placeholder: '会话输入'),
                    OptionMenu(
                      label: '模型',
                      text: '选择模型',
                      compact: true,
                      options: [
                        for (var index = 1; index <= 30; index++) OptionItem(value: '$index', label: 'Model $index'),
                      ],
                      onSelect: onSelect,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

/// 滑桿外面的「默认」（滑桿上面也寫著「默认」，照按鈕找）。
final reset = find.byWidgetPredicate(
  (widget) => widget is Semantics && widget.properties.button == true && widget.properties.label == '默认',
);
final track = find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.slider == true);

/// 選單在手機畫面上的位置（這一塊貼著畫面底部，測試裡的座標就是手機畫面上的座標，跟網頁端量的同一種）。
Rect menuRect(WidgetTester tester) => tester.getRect(menu);

/// 跟網頁端量到的 [left, top, width, height] 比，差不到 1。照內容定寬的選單，寬度另外容許 `width`：Linux 的 Chromium
/// 把每個字的寬取整數（量到的字寬都是整數），Flutter 照小數排，一整行差 1–2。
void expectRect(Rect rect, List<double> web, {double width = 1, double left = 1}) {
  expect(rect.left, moreOrLessEquals(web[0], epsilon: left), reason: 'left');
  expect(rect.top, moreOrLessEquals(web[1], epsilon: 1), reason: 'top');
  expect(rect.width, moreOrLessEquals(web[2], epsilon: width), reason: 'width');
  expect(rect.height, moreOrLessEquals(web[3], epsilon: 1), reason: 'height');
}

Future<void> open(WidgetTester tester, String chip) async {
  await tester.tap(find.bySemanticsLabel(chip));
  await tester.pumpAndSettle();
}

/// 點選單外面（這一塊的左上角）。
Future<void> away(WidgetTester tester) async {
  await tester.tapAt(tester.getTopLeft(find.byKey(shot)) + const Offset(4, 4));
  await tester.pumpAndSettle();
}

/// 審批模式的膠囊（會話的輸入卡左下）：選了就換成選的那一個。
Widget modeMenu({
  required ValueNotifier<String> value,
  List<OptionItem> options = modes,
  List<String>? picked,
  bool disabled = false,
}) => ValueListenableBuilder(
  valueListenable: value,
  builder: (context, current, _) => OptionMenu(
    label: '审批模式',
    icon: TapIcon.shieldCheck,
    text: options.firstWhere((item) => item.value == current).label,
    look: ChipLook.mode,
    value: current,
    options: options,
    disabled: disabled,
    onSelect: (next) {
      picked?.add(next);
      value.value = next;
    },
  ),
);

/// 思考強度的滑桿（`confirm` 是會話裡的：按確認鍵才換）。
Widget effortMenu({required ValueNotifier<String> value, required bool confirm, List<String>? picked}) =>
    ValueListenableBuilder(
      valueListenable: value,
      builder: (context, current, _) {
        final options = confirm ? sessionEfforts : draftEfforts;
        return OptionMenu(
          label: '思考强度',
          text: options.firstWhere((item) => item.value == current).label,
          look: ChipLook.effort,
          value: current,
          options: options,
          slider: OptionSlider(low: '更快', high: '更强', reset: 'auto', confirm: confirm, accent: claudeAccent),
          onSelect: (next) {
            picked?.add(next);
            value.value = next;
          },
        );
      },
    );

/// 模型（精簡，底下一個開關、一個動作）。
Widget modelMenu({
  String value = 'opus',
  bool fast = false,
  bool stay = false,
  bool fastDisabled = false,
  ValueChanged<bool>? onFast,
  VoidCallback? onOther,
  ValueChanged<String>? onSelect,
}) => OptionMenu(
  label: '模型',
  text: models.firstWhere((item) => item.value == value).label,
  look: ChipLook.model,
  compact: true,
  value: value,
  options: models,
  toggles: [
    OptionToggle(
      label: '快速模式',
      checked: fast,
      stay: stay,
      disabled: fastDisabled,
      title: fastDisabled ? '这个模型不支持快速模式' : null,
      onChange: onFast ?? (_) {},
    ),
  ],
  actions: [OptionAction(label: '其他模型…', icon: TapIcon.squareTerminal, run: onOther ?? () {})],
  onSelect: onSelect,
);

Widget projectMenu() => OptionMenu(
  label: '项目目录',
  icon: TapIcon.folder,
  text: 'web-app',
  value: 'p1',
  options: const [OptionItem(value: 'p1', label: 'web-app', description: '/var/tmp/tap-preview/flutter/p')],
  actions: [OptionAction(label: '添加项目目录…', icon: TapIcon.folderPlus, run: () {})],
);

Widget cliMenu() => const OptionMenu(
  label: 'CLI',
  icon: TapIcon.bot,
  glyph: AgentIcon('claude', size: 14),
  text: 'Claude Code',
  value: 'claude',
  options: [
    OptionItem(value: 'claude', label: 'Claude Code', description: 'Anthropic 的 Claude Code'),
    OptionItem(value: 'codex', label: 'Codex', description: 'OpenAI 的 Codex CLI'),
    OptionItem(value: 'shell', label: '终端', description: '在项目目录里开一个终端'),
  ],
);

/// 是不是打勾的那一項（無障礙語意的 checked）。
void expectChecked(WidgetTester tester, String label, bool checked) =>
    expect(tester.getSemantics(find.bySemanticsLabel(label)), isSemantics(isChecked: checked));

/// 按不按得下（無障礙語意的 enabled）。
void expectEnabled(WidgetTester tester, String label, bool enabled) =>
    expect(tester.getSemantics(find.bySemanticsLabel(label)), isSemantics(isEnabled: enabled));

/// 滑桿上面寫著挑到的那一級。
String sliderValue(WidgetTester tester) => tester.getSemantics(track).value;

void main() {
  for (final (size, keyboard) in [(13, 0.0), (16, 360.0)]) {
    testWidgets('長模型選單留在安全區內並可點選第一項（字號 $size、鍵盤 $keyboard）', (tester) async {
      await phone(tester);
      const safeTop = 62.0;
      const safeBottom = 34.0;
      tester.view.viewPadding = const FakeViewPadding(top: safeTop * 3, bottom: safeBottom * 3);
      tester.view.padding = FakeViewPadding(top: safeTop * 3, bottom: keyboard == 0 ? safeBottom * 3 : 0);
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard * 3);
      final picked = <String>[];
      await tester.pumpWidget(longModelMenu(onSelect: picked.add, brightness: Brightness.light, size: size));
      await open(tester, '模型：选择模型');
      final rect = menuRect(tester);
      expect(rect.top, greaterThanOrEqualTo(safeTop + 7));
      expect(rect.bottom, lessThan(874 - (keyboard == 0 ? safeBottom : keyboard + keyboardBarHeight)));
      final first = find.bySemanticsLabel('Model 1');
      expect(tester.getRect(first).top, greaterThan(rect.top));
      await tester.tapAt(tester.getCenter(first));
      await tester.pumpAndSettle();
      expect(picked, ['1']);
      expect(menu, findsNothing);
    });
  }
  group('截圖', () {
    for (final brightness in Brightness.values) {
      final name = brightness.name;
      testWidgets('審批模式（$name）', (tester) async {
        await phone(tester);
        final value = ValueNotifier('default');
        await tester.pumpWidget(
          stage(brightness, Stack(children: [at(sessionMode.dx, sessionMode.dy, modeMenu(value: value))])),
        );
        await open(tester, '审批模式：Manual');
        await expectLater(find.byKey(shot), matchesGoldenFile('goldens/option_menu_mode_$name.png'));
      });

      // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
      if (brightness == Brightness.light) {
        testWidgets('模型（$name）', (tester) async {
          await phone(tester);
          await tester.pumpWidget(
            stage(brightness, Stack(children: [at(sessionModel.dx, sessionModel.dy, modelMenu())])),
          );
          await open(tester, '模型：Opus');
          await expectLater(find.byKey(shot), matchesGoldenFile('goldens/option_menu_model_$name.png'));
        });
      }

      // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
      if (brightness == Brightness.light) {
        testWidgets('思考強度：新会话頁（$name）', (tester) async {
          await phone(tester);
          final value = ValueNotifier('auto');
          await tester.pumpWidget(
            stage(
              brightness,
              Stack(children: [at(draftEffort.dx, draftEffort.dy, effortMenu(value: value, confirm: false))]),
            ),
          );
          await open(tester, '思考强度：默认');
          await expectLater(find.byKey(shot), matchesGoldenFile('goldens/option_menu_effort_$name.png'));
        });
      }

      // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
      if (brightness == Brightness.light) {
        testWidgets('思考強度：會話裡挑了另一級（$name）', (tester) async {
          await phone(tester);
          final value = ValueNotifier('high');
          await tester.pumpWidget(
            stage(
              brightness,
              Stack(children: [at(draftEffort.dx, draftEffort.dy, effortMenu(value: value, confirm: true))]),
            ),
          );
          await open(tester, '思考强度：High');
          await tester.tapAt(tester.getRect(track).centerLeft + const Offset(4, 0));
          await tester.pumpAndSettle();
          await expectLater(find.byKey(shot), matchesGoldenFile('goldens/option_menu_effort_confirm_$name.png'));
        });
      }

      testWidgets('危險的選項先確認（$name）', (tester) async {
        await phone(tester);
        final value = ValueNotifier('default');
        await tester.pumpWidget(
          stage(
            brightness,
            Stack(
              children: [
                at(sessionMode.dx, sessionMode.dy, modeMenu(value: value, options: [...modes, bypass])),
              ],
            ),
          ),
        );
        await open(tester, '审批模式：Manual');
        await tester.tap(find.bySemanticsLabel('Bypass permissions'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pumpAndSettle();
        await expectLater(find.byKey(shot), matchesGoldenFile('goldens/option_menu_danger_$name.png'));
      });

      // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
      if (brightness == Brightness.light) {
        testWidgets('項目目錄（$name）', (tester) async {
          await phone(tester);
          await tester.pumpWidget(
            stage(
              brightness,
              Stack(
                children: [
                  at(draftProject.dx, draftProject.dy, projectMenu()),
                  at(draftCli.dx, draftCli.dy, cliMenu()),
                ],
              ),
            ),
          );
          await open(tester, '项目目录：web-app');
          await expectLater(find.byKey(shot), matchesGoldenFile('goldens/option_menu_project_$name.png'));
        });
      }
    }
  });

  testWidgets('跟網頁端量到的位置與大小一樣（差不到 1）：浮在膠囊上方 6、左緣對齊，放不下時往左移；寬照內容', (tester) async {
    await phone(tester);
    final mode = ValueNotifier('default');
    final effort = ValueNotifier('auto');
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [
            at(sessionMode.dx, sessionMode.dy, modeMenu(value: mode)),
            at(sessionModel.dx, sessionModel.dy, modelMenu()),
            at(draftProject.dx, draftProject.dy, projectMenu()),
            at(draftCli.dx, draftCli.dy, cliMenu()),
          ],
        ),
      ),
    );
    // 手機審批模式改成 32 見方的圖示；帶框的 24.14，跟模型排成一對的思考強度 27.33（Flutter 的文字行高
    // 取整數：15.32 畫成 15，所以是 27）。
    expect(tester.getSize(find.bySemanticsLabel('审批模式：Manual')).height, moreOrLessEquals(32, epsilon: 0.01));
    expect(tester.getSize(find.bySemanticsLabel('项目目录：web-app')).height, moreOrLessEquals(24.14, epsilon: 0.01));
    expect(tester.getSize(find.bySemanticsLabel('审批模式：Manual')).width, moreOrLessEquals(32, epsilon: 0.01));
    // 項目目錄的字是西文：網頁端量的是 Linux 上思源黑體的西文，App 是 Inter，寬一點（差 1.3），容許 2。
    expect(tester.getSize(find.bySemanticsLabel('项目目录：web-app')).width, moreOrLessEquals(99, epsilon: 2));

    await open(tester, '审批模式：Manual');
    expectRect(menuRect(tester), [46.5625, 661.078125, 245.142857, 139]);
    // 手機一項一行 33 高。
    expect(tester.getSize(find.bySemanticsLabel('Accept edits')).height, moreOrLessEquals(33, epsilon: 0.01));
    await away(tester);

    await open(tester, '模型：Opus');
    expectRect(menuRect(tester), [148.857143, 511.375, 245.142857, 287]);
    await away(tester);

    await open(tester, '项目目录：web-app');
    expectRect(menuRect(tester), [13, 667.796875, 245.142857, 82], width: 2.5);
    await away(tester);

    await open(tester, 'CLI：Claude Code');
    // 寬照內容且受手機上限 245.14 約束，放得下不往左移。
    expectRect(menuRect(tester), [118, 643.796875, 245.142857, 106], width: 7, left: 2.5);
    await away(tester);

    // 思考強度的膠囊跟會話的模型膠囊疊在同一個位置（網頁端兩個量自不同的頁面），另外放。
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(children: [at(draftEffort.dx, draftEffort.dy, effortMenu(value: effort, confirm: false))]),
      ),
    );
    expect(tester.getSize(find.bySemanticsLabel('思考强度：默认')).height, moreOrLessEquals(27.33, epsilon: 0.5));
    await open(tester, '思考强度：默认');
    expectRect(menuRect(tester), [160, 621.953125, 234, 164]);
    // 滑桿：210 寬（選單 234 減去內距 22 與框 2）、26 高（28 × 13/14）。
    expect(tester.getSize(track).width, moreOrLessEquals(210, epsilon: 0.01));
    expect(tester.getSize(track).height, moreOrLessEquals(26, epsilon: 0.01));
  });

  testWidgets('打開：手機上一項一行、名稱後面接說明、不寫標題；目前的值打勾；選了收起並送出，選目前的值也送出', (tester) async {
    await phone(tester);
    final value = ValueNotifier('default');
    final picked = <String>[];
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [at(sessionMode.dx, sessionMode.dy, modeMenu(value: value, picked: picked))],
        ),
      ),
    );
    expect(find.text('Accept edits'), findsNothing);
    await open(tester, '审批模式：Manual');
    expect(find.text('Accept edits'), findsOneWidget);
    expect(find.text('改文件、执行命令前先问你'), findsOneWidget);
    expect(find.text('审批模式'), findsNothing);
    expectChecked(tester, 'Manual', true);
    expectChecked(tester, 'Accept edits', false);
    await tester.tap(find.bySemanticsLabel('Accept edits'));
    await tester.pumpAndSettle();
    expect(picked, ['acceptEdits']);
    expect(find.text('Plan mode'), findsNothing);
    await open(tester, '审批模式：Accept edits');
    expectChecked(tester, 'Accept edits', true);
    await tester.tap(find.bySemanticsLabel('Accept edits'));
    await tester.pumpAndSettle();
    expect(picked, ['acceptEdits', 'acceptEdits']);
  });

  testWidgets('打開時選單在送給平台的語意樹裡（iOS 的 VoiceOver 讀得到）：原生平台不擋掉膠囊', (tester) async {
    await phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [at(sessionMode.dx, sessionMode.dy, modeMenu(value: ValueNotifier('default'), picked: []))],
        ),
      ),
    );
    await open(tester, '审批模式：Manual');
    // 照點擊順序從根節點走，跟送給平台的一樣：選單在瀏覽順序上接在膠囊底下，膠囊不在樹裡時選單也被拿掉。
    final labels = <String>[];
    void walk(SemanticsNode node) {
      labels.add(node.label);
      node.debugListChildrenInOrder(DebugSemanticsDumpOrder.inverseHitTest).forEach(walk);
    }

    walk(tester.getSemantics(find.bySemanticsLabel('Accept edits')).owner!.rootSemanticsNode!);
    expect(labels, containsAll(['审批模式：Manual', 'Accept edits', 'Plan mode']));
    semantics.dispose();
  });

  testWidgets('點了外面收起、不送出；收起的 120ms 裡點得到底下的東西', (tester) async {
    await phone(tester);
    final value = ValueNotifier('default');
    final picked = <String>[];
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [at(sessionMode.dx, sessionMode.dy, modeMenu(value: value, picked: picked))],
        ),
      ),
    );
    await open(tester, '审批模式：Manual');
    final plan = tester.getCenter(find.text('Plan mode'));
    await tester.tapAt(tester.getTopLeft(find.byKey(shot)) + const Offset(4, 4));
    await tester.pump();
    // 正在淡出（還畫著）：已經點不到，點了也不算選。
    expect(find.text('Plan mode'), findsOneWidget);
    await tester.tapAt(plan);
    await tester.pumpAndSettle();
    expect(find.text('Plan mode'), findsNothing);
    expect(picked, isEmpty);
  });

  testWidgets('不是手機（寬 1280）：上面寫選單的標題，一項兩行（名稱下面一行說明）；精簡的照舊一項一行', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final value = ValueNotifier('default');
    await tester.pumpWidget(
      wrap(
        Overlay.wrap(
          child: Stack(
            children: [
              Positioned(left: 40, top: 800, child: modeMenu(value: value)),
              Positioned(left: 400, top: 800, child: modelMenu()),
            ],
          ),
        ),
        Brightness.light,
      ),
    );
    await open(tester, '审批模式：Manual');
    expect(find.text('审批模式'), findsOneWidget);
    // 兩行的一項至少 42 高：名稱在上、說明在下。
    final name = tester.getRect(find.text('Accept edits'));
    final note = tester.getRect(find.text('直接改文件，其他操作仍会先问'));
    expect(note.top, greaterThan(name.bottom));
    expect(note.left, name.left);
    expect(tester.getSize(find.bySemanticsLabel('Accept edits')).height, greaterThanOrEqualTo(42));
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await open(tester, '模型：Opus');
    expect(find.text('模型'), findsNothing);
    final model = tester.getRect(find.text('Sonnet'));
    final detail = tester.getRect(find.text('最新的 Sonnet，适合日常编码'));
    expect(detail.left, greaterThan(model.right));
    expect(tester.getSize(find.bySemanticsLabel('Sonnet')).height, moreOrLessEquals(33, epsilon: 0.01));
  });

  testWidgets('開關：切了送出並收起；`stay` 的留著；停用的按不下。動作：做了收起', (tester) async {
    await phone(tester);
    final changes = <bool>[];
    var others = 0;
    var fast = false;
    var stay = false;
    var fastDisabled = false;
    late StateSetter refresh;
    await tester.pumpWidget(
      stage(
        Brightness.light,
        StatefulBuilder(
          builder: (context, setState) {
            refresh = setState;
            return Stack(
              children: [
                at(
                  sessionModel.dx,
                  sessionModel.dy,
                  modelMenu(
                    fast: fast,
                    stay: stay,
                    fastDisabled: fastDisabled,
                    onFast: (on) {
                      changes.add(on);
                      setState(() => fast = on);
                    },
                    onOther: () => others++,
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
    await open(tester, '模型：Opus');
    expect(tester.getSemantics(find.bySemanticsLabel('快速模式')), isSemantics(isToggled: false));
    await tester.tap(find.bySemanticsLabel('快速模式'));
    await tester.pumpAndSettle();
    expect(changes, [true]);
    expect(find.text('快速模式'), findsNothing);

    refresh(() => stay = true);
    await tester.pump();
    await open(tester, '模型：Opus');
    expect(tester.getSemantics(find.bySemanticsLabel('快速模式')), isSemantics(isToggled: true));
    await tester.tap(find.bySemanticsLabel('快速模式'));
    await tester.pumpAndSettle();
    expect(changes, [true, false]);
    // 留著，開關照新的值。
    expect(tester.getSemantics(find.bySemanticsLabel('快速模式')), isSemantics(isToggled: false));

    await tester.tap(find.bySemanticsLabel('其他模型…'));
    await tester.pumpAndSettle();
    expect(others, 1);
    expect(find.text('其他模型…'), findsNothing);

    refresh(() => fastDisabled = true);
    await tester.pump();
    await open(tester, '模型：Opus');
    expectEnabled(tester, '快速模式', false);
    await tester.tap(find.bySemanticsLabel('快速模式'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(changes, [true, false]);
  });

  testWidgets('危險的選項先在選單裡確認：0.6 秒內按不下，取消回到清單，Esc 先退回清單再關；已經是它時不用確認', (tester) async {
    await phone(tester);
    final value = ValueNotifier('default');
    final picked = <String>[];
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [
            at(sessionMode.dx, sessionMode.dy, modeMenu(value: value, options: [...modes, bypass], picked: picked)),
          ],
        ),
      ),
    );
    await open(tester, '审批模式：Manual');
    expect(find.text('Bypass permissions'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Bypass permissions'));
    await tester.pump();
    expect(find.text('切换到Bypass permissions？'), findsOneWidget);
    expect(find.text(bypassWarning), findsOneWidget);
    expect(find.text('Accept edits'), findsNothing);
    // 剛出現的 0.6 秒按不下。
    expectEnabled(tester, '确认切换', false);
    await tester.tap(find.bySemanticsLabel('确认切换'));
    await tester.pump();
    expect(picked, isEmpty);
    // 取消：回到清單。
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pumpAndSettle();
    expect(find.text('Accept edits'), findsOneWidget);
    // Esc：先退回清單，再按一次才關。
    await tester.tap(find.bySemanticsLabel('Bypass permissions'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('切换到Bypass permissions？'), findsNothing);
    expect(find.text('Accept edits'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Accept edits'), findsNothing);
    // 等 0.6 秒後確認：送出並收起。
    await open(tester, '审批模式：Manual');
    await tester.tap(find.bySemanticsLabel('Bypass permissions'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 650));
    expectEnabled(tester, '确认切换', true);
    await tester.tap(find.bySemanticsLabel('确认切换'));
    await tester.pumpAndSettle();
    expect(picked, ['bypassPermissions']);
    expect(find.text('切换到Bypass permissions？'), findsNothing);
    // 已經是它：選了直接送出。
    await open(tester, '审批模式：Bypass permissions');
    await tester.tap(find.bySemanticsLabel('Bypass permissions'));
    await tester.pumpAndSettle();
    expect(picked, ['bypassPermissions', 'bypassPermissions']);
  });

  testWidgets('滑桿（會話裡）：點、拖只是挑，按確認鍵才換；挑的跟現在的一樣時按不下；點了外面就是不換', (tester) async {
    await phone(tester);
    final value = ValueNotifier('high');
    final picked = <String>[];
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [at(draftEffort.dx, draftEffort.dy, effortMenu(value: value, confirm: true, picked: picked))],
        ),
      ),
    );
    await open(tester, '思考强度：High');
    expect(sliderValue(tester), 'High');
    expect(find.text('当前：High'), findsOneWidget);
    expect(find.text('需要验证、可能有边界情况的工作'), findsOneWidget);
    expectEnabled(tester, '确认切换', false);
    // 點最左邊那一格：只是挑。
    final rect = tester.getRect(track);
    await tester.tapAt(rect.centerLeft + const Offset(4, 0));
    await tester.pumpAndSettle();
    expect(sliderValue(tester), 'Low');
    expect(find.text('快速往返、逐条看结果：构思、初稿、改名'), findsOneWidget);
    expect(picked, isEmpty);
    expectEnabled(tester, '确认切换', true);
    // 挑回現在用的：確認鍵又按不下。
    await tester.tapAt(rect.center);
    await tester.pumpAndSettle();
    expect(sliderValue(tester), 'High');
    expectEnabled(tester, '确认切换', false);
    // 拖到最右邊，點了外面：不換。
    final drag = await tester.startGesture(rect.centerLeft + const Offset(4, 0));
    await tester.pump();
    expect(sliderValue(tester), 'Low');
    await drag.moveTo(rect.centerRight - const Offset(2, 0));
    await tester.pump();
    expect(sliderValue(tester), 'Max');
    await drag.up();
    await tester.pumpAndSettle();
    await away(tester);
    expect(picked, isEmpty);
    expect(find.text('当前：High'), findsNothing);
    // 再打開是現在用的；挑了按確認鍵才換。
    await open(tester, '思考强度：High');
    expect(sliderValue(tester), 'High');
    await tester.tapAt(tester.getRect(track).centerRight - const Offset(2, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('确认切换'));
    await tester.pumpAndSettle();
    expect(picked, ['max']);
    expect(find.text('当前：Max'), findsNothing);
  });

  testWidgets('滑桿（新会话頁）：點了外面照挑的換；「默认」在滑桿外面，挑到時打勾', (tester) async {
    await phone(tester);
    final value = ValueNotifier('auto');
    final picked = <String>[];
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [at(draftEffort.dx, draftEffort.dy, effortMenu(value: value, confirm: false, picked: picked))],
        ),
      ),
    );
    await open(tester, '思考强度：默认');
    expect(sliderValue(tester), '默认');
    expect(find.text('拖动或点一格选强度'), findsOneWidget);
    expect(find.text('确认切换'), findsNothing);
    expect(tester.getSemantics(reset), isSemantics(isSelected: true));
    await tester.tapAt(tester.getRect(track).center);
    await tester.pumpAndSettle();
    expect(sliderValue(tester), 'High');
    expect(tester.getSemantics(reset), isSemantics(isSelected: false));
    expect(picked, isEmpty);
    await away(tester);
    expect(picked, ['high']);
    // 挑「默认」再點外面。
    await open(tester, '思考强度：High');
    await tester.tap(reset);
    await tester.pumpAndSettle();
    expect(sliderValue(tester), '默认');
    await away(tester);
    expect(picked, ['high', 'auto']);
    // 沒挑別的：點外面只是收起。
    await open(tester, '思考强度：默认');
    await away(tester);
    expect(picked, ['high', 'auto']);
  });

  testWidgets('用手指打開不搶輸入框的焦點；Esc 收起選單，不傳到輸入框（不會中斷 CLI）', (tester) async {
    await phone(tester);
    final value = ValueNotifier('default');
    final field = FocusNode();
    addTearDown(field.dispose);
    var escapes = 0;
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [
            Positioned(
              left: 13,
              right: 13,
              top: 200,
              child: Focus(
                onKeyEvent: (node, event) {
                  if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) escapes++;
                  return KeyEventResult.ignored;
                },
                child: CupertinoTextField(focusNode: field),
              ),
            ),
            at(sessionMode.dx, sessionMode.dy, modeMenu(value: value)),
          ],
        ),
      ),
    );
    field.requestFocus();
    await tester.pump();
    await open(tester, '审批模式：Manual');
    expect(field.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Accept edits'), findsNothing);
    expect(escapes, 0);
    expect(field.hasFocus, isTrue);
    // 選了之後焦點照樣在輸入框。
    await open(tester, '审批模式：Manual');
    await tester.tap(find.bySemanticsLabel('Plan mode'));
    await tester.pumpAndSettle();
    expect(field.hasFocus, isTrue);
    // 選單收起之後 Esc 照常傳給輸入框。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(escapes, 1);
  });

  testWidgets('手機：無障礙的點按（沒有指標事件）打開也不搶輸入框的焦點', (tester) async {
    await phone(tester);
    final field = FocusNode();
    addTearDown(field.dispose);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [
            Positioned(left: 13, right: 13, top: 200, child: CupertinoTextField(focusNode: field)),
            at(sessionMode.dx, sessionMode.dy, modeMenu(value: ValueNotifier('default'))),
          ],
        ),
      ),
    );
    field.requestFocus();
    await tester.pump();
    tester.semantics.tap(find.semantics.byLabel('审批模式：Manual'));
    await tester.pumpAndSettle();
    expect(find.text('Accept edits'), findsOneWidget);
    expect(field.hasFocus, isTrue);
    semantics.dispose();
  });

  testWidgets('用鍵盤：Enter 打開、焦點在打勾的那一項，方向鍵移動、Enter 選、焦點回到膠囊；數字鍵直接選第幾項', (tester) async {
    await phone(tester);
    final value = ValueNotifier('default');
    final picked = <String>[];
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [at(sessionMode.dx, sessionMode.dy, modeMenu(value: value, picked: picked))],
        ),
      ),
    );
    final chip = Focus.of(tester.element(find.byType(OptionChip)));
    chip.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Accept edits'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(picked, ['acceptEdits']);
    expect(find.text('Plan mode'), findsNothing);
    expect(Focus.of(tester.element(find.byType(OptionChip))).hasFocus, isTrue);
    // 往上移過第一項會繞到最後一項。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(find.text('Plan mode'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(picked, ['acceptEdits', 'auto']);
    // 數字鍵。
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.digit3);
    await tester.pumpAndSettle();
    expect(picked, ['acceptEdits', 'auto', 'plan']);
  });

  testWidgets('用鍵盤打開滑桿：焦點在滑桿上，左右鍵挑、Enter 換（沒換就收起）', (tester) async {
    await phone(tester);
    final value = ValueNotifier('high');
    final picked = <String>[];
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [at(draftEffort.dx, draftEffort.dy, effortMenu(value: value, confirm: true, picked: picked))],
        ),
      ),
    );
    Focus.of(tester.element(find.text('High'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(sliderValue(tester), 'High');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(sliderValue(tester), 'Extra high');
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pumpAndSettle();
    expect(sliderValue(tester), 'Max');
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(sliderValue(tester), 'Low');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(picked, ['low']);
    // 沒換：Enter 只是收起。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(sliderValue(tester), 'Low');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('当前：Low'), findsNothing);
    expect(picked, ['low']);
  });

  testWidgets('停用時點了不打開；打開時被停用就收起', (tester) async {
    await phone(tester);
    final value = ValueNotifier('default');
    var disabled = true;
    late StateSetter refresh;
    await tester.pumpWidget(
      stage(
        Brightness.light,
        StatefulBuilder(
          builder: (context, setState) {
            refresh = setState;
            return Stack(
              children: [at(sessionMode.dx, sessionMode.dy, modeMenu(value: value, disabled: disabled))],
            );
          },
        ),
      ),
    );
    await tester.tap(find.bySemanticsLabel('审批模式：Manual'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.text('Accept edits'), findsNothing);
    refresh(() => disabled = false);
    await tester.pump();
    await open(tester, '审批模式：Manual');
    expect(find.text('Accept edits'), findsOneWidget);
    refresh(() => disabled = true);
    await tester.pumpAndSettle();
    expect(find.text('Accept edits'), findsNothing);
  });

  testWidgets('會話切走了（不在眼前、保持掛載）：打開的選單直接拿掉', (tester) async {
    await phone(tester);
    final value = ValueNotifier('default');
    var visible = true;
    late StateSetter refresh;
    await tester.pumpWidget(
      stage(
        Brightness.light,
        StatefulBuilder(
          builder: (context, setState) {
            refresh = setState;
            return TickerMode(
              enabled: visible,
              child: Stack(children: [at(sessionMode.dx, sessionMode.dy, modeMenu(value: value))]),
            );
          },
        ),
      ),
    );
    await open(tester, '审批模式：Manual');
    refresh(() => visible = false);
    await tester.pump();
    await tester.pump();
    expect(find.text('Accept edits'), findsNothing);
  });

  testWidgets('上方放不下、下方比較寬才往下展開', (tester) async {
    await phone(tester);
    final value = ValueNotifier('default');
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [Positioned(left: 46, top: 40, child: modeMenu(value: value))],
        ),
      ),
    );
    await open(tester, '审批模式：Manual');
    final chip = tester.getRect(find.byWidgetPredicate((widget) => widget is OptionChip));
    final rect = tester.getRect(menu);
    expect(rect.top, moreOrLessEquals(chip.bottom + 6, epsilon: 0.01));
    expect(rect.left, moreOrLessEquals(46, epsilon: 0.01));
  });

  testWidgets('分段的選單：每段一個名稱，選了照那一段送出；底下的小字', (tester) async {
    await phone(tester);
    final picked = <String>[];
    await tester.pumpWidget(
      stage(
        Brightness.light,
        Stack(
          children: [
            at(
              sessionModel.dx,
              sessionModel.dy,
              OptionMenu(
                label: '模型',
                text: 'GPT-6.1',
                look: ChipLook.model,
                sections: [
                  OptionSection(
                    label: '模型',
                    value: 'gpt-6.1',
                    options: const [
                      OptionItem(value: 'gpt-6.1', label: 'GPT-6.1'),
                      OptionItem(value: 'gpt-6.1-mini', label: 'GPT-6.1 mini'),
                    ],
                    onSelect: (next) => picked.add('model:$next'),
                  ),
                  OptionSection(
                    label: '推理强度',
                    value: 'medium',
                    options: const [
                      OptionItem(value: 'low', label: 'Low'),
                      OptionItem(value: 'medium', label: 'Medium'),
                    ],
                    onSelect: (next) => picked.add('effort:$next'),
                    note: '推理越强，用量越多',
                  ),
                ],
                note: '按用量计费',
              ),
            ),
          ],
        ),
      ),
    );
    await open(tester, '模型：GPT-6.1');
    expect(find.text('推理强度'), findsOneWidget);
    expect(find.text('推理越强，用量越多'), findsOneWidget);
    expect(find.text('按用量计费'), findsOneWidget);
    expectChecked(tester, 'Medium', true);
    await tester.tap(find.bySemanticsLabel('Low'));
    await tester.pumpAndSettle();
    expect(picked, ['effort:low']);
  });
}
