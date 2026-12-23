// 按鈕的鍵盤焦點在畫面上的順序與樣子（對應 Chromium 按 Tab 的焦點順序，見 lib/ui/key_focus.dart）：
// - 電腦版外框：會話欄（或收起的那一排）→ 拖寬的把手 → 收起展開鍵 → 會話區，一塊走完再換下一塊。
// - 設定：關閉 → 搜尋 → 分類欄 → 右邊那一類；分段選擇只有選中的一段在 Tab 的順序裡，方向鍵換、焦點跟著；開關列的外框畫在
//   開關外面，能點的整列畫在裡面。
// - 對話框：Tab 在對話框裡輪流，Esc 收起後焦點回到打開它的按鈕。
// - 截圖：外框在幾種按鈕上的樣子（淺色、深色）。
import 'package:flutter/semantics.dart' show SemanticsProperties;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/pages/desktop_shell.dart';
import 'package:tap_code/pages/session/topbar.dart' show TopbarButton;
import 'package:tap_code/pages/settings/parts.dart' show SettingsSeg;
import 'package:tap_code/pages/sidebar.dart' show DeskIconButton, QuickRow;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/agent_pages.dart' show SettingsCard, SettingRow, SettingSwitch;
import 'package:tap_code/ui/controls.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/menu_focus.dart';
import 'package:tap_code/ui/sheet.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'settings_test.dart' as settings show open;

/// 現在拿著焦點的元件的名稱：輸入框寫「输入框」；不然往下找第一個有名稱的 Semantics，找不到再往上找（拖寬的把手名稱
/// 在 Focus 外面）。
String? focusedName() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return null;
  if (context.findAncestorStateOfType<EditableTextState>() != null) return '输入框';
  String? name;
  void visit(Element element) {
    if (name != null) return;
    final widget = element.widget;
    if (widget is Semantics && (widget.properties.label?.isNotEmpty ?? false)) {
      name = widget.properties.label;
      return;
    }
    element.visitChildren(visit);
  }

  (context as Element).visitChildren(visit);
  return name ?? context.findAncestorWidgetOfExactType<Semantics>()?.properties.label;
}

Future<String?> tab(WidgetTester tester, {bool back = false}) async {
  if (back) await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
  await tester.sendKeyEvent(LogicalKeyboardKey.tab);
  if (back) await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  return focusedName();
}

int rings(WidgetTester tester) => tester
    .widgetList<CustomPaint>(find.byType(CustomPaint))
    .where((paint) => paint.foregroundPainter is FocusRingPainter)
    .length;

Widget desktop(Widget child, {Brightness brightness = Brightness.light}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: false,
    child: TapThemeScope(brightness: brightness, child: child!),
  ),
  home: child,
);

void main() {
  testWidgets('電腦版外框：會話欄 → 拖寬的把手 → 收起鍵 → 會話區（網頁端的 DOM 順序，不照位置交錯）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final prefs = Prefs.memory({'sidebar': true});
    await tester.pumpWidget(
      desktop(
        DesktopShell(
          prefs: prefs,
          waiting: 0,
          rail: const SizedBox(),
          sidebar: Padding(
            padding: const EdgeInsets.only(top: 44),
            child: Column(
              children: [
                QuickRow(icon: TapIcon.squarePen, label: '新会话', onTap: () {}),
                QuickRow(icon: TapIcon.search, label: '搜索', onTap: () {}),
                const Spacer(),
                DeskIconButton(icon: TapIcon.settings, label: '设置', onTap: () {}),
              ],
            ),
          ),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [TopbarButton(icon: TapIcon.ellipsis, label: '更多操作', onTap: () {})],
              ),
              const Spacer(),
              TapButton(label: '发送', onPressed: () {}),
            ],
          ),
        ),
      ),
    );
    final order = [for (var i = 0; i < 8; i++) await tab(tester)];
    expect(order, ['新会话', '搜索', '设置', '调整会话栏宽度', '收起侧栏', '更多操作', '发送', '新会话']);
    // 倒著走：會話區 → 收起鍵 → 把手 → 會話欄的最後一顆。
    expect([for (var i = 0; i < 4; i++) await tab(tester, back: true)], ['发送', '更多操作', '收起侧栏', '调整会话栏宽度']);
  });

  testWidgets('設定（電腦）：關閉 → 搜尋 → 分類欄走完 → 右邊那一類；分段選擇只停選中的一段，方向鍵換', (tester) async {
    await settings.open(tester, desktop: true);
    // 打開後焦點在第一顆（關閉鍵；網頁端 overlay.ts 的 focus: 'first'），滑鼠打開的不畫外框。
    expect(focusedName(), '关闭');
    expect(rings(tester), 0);
    final order = [for (var i = 0; i < 25; i++) await tab(tester)];
    // 搜尋框固定在最頂端，接著本设备大區標頭與各分類；伺服器選擇器（「查看哪台服务器的设置」）位於「本设备」與伺服器分組之間。
    expect(order.take(4), ['输入框', '分类：本设备，5项', '外观', '输入']);
    final perf = order.indexOf('性能');
    expect(perf, greaterThan(3));
    expect(order[perf + 1], '版本与更新');
    expect(order[perf + 2], '查看哪台服务器的设置');
    expect(order[perf + 3], '分类：Agent 与对话，4项');
    // 分類欄一列一列走完（「设备与访问令牌」是最後一列）才進右邊那一欄。
    final logs = order.indexOf('日志');
    final lastSection = order.indexOf('设备与访问令牌');
    expect(logs, greaterThan(perf + 3));
    expect(lastSection, greaterThan(logs));
    expect(
      order.sublist(1, lastSection + 1).where((item) => !(item ?? '').startsWith('分类：')),
      everyElement(isNot(contains('：'))),
    );
    expect(order[lastSection + 1], isNot('关闭'));
    debugPrint('設定的順序：$order');
  });

  for (final brightness in lightOnly) {
    testWidgets('設定（電腦）：用鍵盤移到分類欄的一列，外框畫在那一列裡面（${brightness.name}）', (tester) async {
      await settings.open(tester, desktop: true, brightness: brightness);
      for (var i = 0; i < 2; i++) {
        await tab(tester);
      }
      expect(await tab(tester), '外观');
      expect(await tab(tester), '输入');
      expect(rings(tester), 1);
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/key_focus_settings_${brightness.name}.png'));
    });
  }

  testWidgets('對話框：Tab 在對話框裡輪流，Esc 收起後焦點回到打開它的按鈕', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      desktop(
        Builder(
          builder: (context) => Center(
            child: TapButton(
              label: '打开',
              onPressed: () => showSheet<void>(
                context,
                title: '对话框',
                builder: (context) => Padding(
                  padding: const EdgeInsets.all(20),
                  child: Row(
                    children: [
                      TapButton(label: '取消', onPressed: () {}),
                      TapButton(label: '确定', primary: true, onPressed: () {}),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    expect(await tab(tester), '打开');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('对话框'), findsOneWidget);
    // 打開後焦點在第一顆（關閉鍵）；用鍵盤打開的畫外框。
    expect(focusedName(), '关闭');
    expect(rings(tester), 1);
    final inside = [for (var i = 0; i < 3; i++) await tab(tester)];
    expect(inside, ['取消', '确定', '关闭']);
    expect(rings(tester), 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('对话框'), findsNothing);
    expect(focusedName(), '打开');
  });

  testWidgets('分段選擇：Tab 只停選中的一段，方向鍵換選擇、焦點跟著；開關列的外框在開關外面', (tester) async {
    var value = 'system';
    var on = false;
    await tester.pumpWidget(
      desktop(
        StatefulBuilder(
          builder: (context, setState) => Center(
            child: SizedBox(
              width: 520,
              child: SettingsCard(
                children: [
                  SettingRow(
                    title: '深浅',
                    trailing: SettingsSeg<String>(
                      label: '深浅',
                      value: value,
                      options: const [('light', '浅色'), ('dark', '深色'), ('system', '跟随系统')],
                      onChanged: (next) => setState(() => value = next),
                    ),
                  ),
                  SettingSwitch(title: '显示性能监看', value: on, onChanged: (next) => setState(() => on = next)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    expect(await tab(tester), '跟随系统');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.pump();
    expect(value, 'dark');
    expect(focusedName(), '深色');
    for (var i = 0; i < 2; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.pump();
    }
    expect(value, 'light', reason: '到底繞回第一段');
    expect(focusedName(), '浅色');
    // 下一個 Tab 跳過另外兩段，到開關列；空白鍵切換。
    expect(await tab(tester), '显示性能监看');
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(on, isTrue);
    expect(rings(tester), 1);
  });

  for (final brightness in lightOnly) {
    testWidgets('外框的樣子：一般按鈕、主要按鈕、膠囊、文字按鈕、圖示鍵、設定的列與開關（${brightness.name}）', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        desktop(
          brightness: brightness,
          Builder(
            builder: (context) => ColoredBox(
              color: TapTheme.colorsOf(context).bg,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 14,
                  children: [
                    Row(
                      spacing: 14,
                      children: [
                        TapButton(label: '取消', onPressed: () {}),
                        TapButton(label: '确认切换', primary: true, small: true, pill: true, onPressed: () {}),
                        TapTextButton(label: '打开改动', onPressed: () {}),
                        TopbarButton(icon: TapIcon.ellipsis, label: '更多操作', onTap: () {}),
                      ],
                    ),
                    SizedBox(
                      width: 420,
                      child: SettingsCard(
                        children: [
                          SettingRow(
                            title: '字体',
                            note: '系统',
                            onTap: () {},
                            semantics: const SemanticsProperties(button: true, label: '字体'),
                          ),
                          SettingSwitch(title: '显示性能监看', value: true, onChanged: (_) {}),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      // 依序用 Tab 移到每一個（只有拿著焦點的那一顆畫外框），截一般按鈕、圖示鍵、設定的列（畫在裡面）與開關（畫在開關外面）。
      const names = ['取消', '确认切换', '打开改动', '更多操作', '字体', '显示性能监看'];
      const shots = {'取消': 'button', '更多操作': 'icon', '字体': 'row', '显示性能监看': 'switch'};
      for (final name in names) {
        expect(await tab(tester), name);
        expect(rings(tester), 1, reason: name);
        final shot = shots[name];
        if (shot != null) {
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('goldens/key_focus_${shot}_${brightness.name}.png'),
          );
        }
      }
    });
  }
}
