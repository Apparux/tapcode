// 電腦版的狀態列（pages/session/status_row.dart）：整個畫面放大 14/13，網頁端寫死的 CSS 像素（膠囊的
// 內距 7、圖示 13、間隔 4／5／8、細條 3×13、額度圈 16、上下文圓 14、疊成兩行的小字 10）要乘 desktopPx 才剛好；跟著字級的
// （整排的高 26u、字級）照觸控的數寫。預期值是網頁端 1280×860 量的（app/tool/spec/measure.mjs 的 status 情境：Claude Code
// 會話、額度 5 小時 37%、本週 12%、Opus 本週 30%；`KIND=shell`
// 是終端會話的直接鍵入）：
//   div.session-status [382.9,824 786.2×26] p=0px 2px gap=12px
//   button.ws-chip.is-branch [384.9,824 71.6×26] p=0px 7px gap=4px：圖示 [391.9 13×13]、名稱 408.9、小箭頭 [440.5 11×11]
//   button.status-changes [464.5,824 26×26]：span.status-stack [471.5,826.5 12×21] gap=1px，每行 10 高
//   button.ws-chip.is-actions [498.5,824 68×26]：圖示 505.5、「动作」522.5、小箭頭 550.5
//   button.session-devices [909.1,824 38×26] gap=4px、button.plugin-chip [955.1,826.4 35×21.3]
//   button.status-overview [998.1,824 55×26]：額度圈 [1005.1,829 16×16]、疊兩行的字 1025.1
//   button.status-machine [1061.1,824 47×26]：細條 [1068.1,830.5 3×13]、[1073.1 3×13]，字 1080.1
//   button.option-context [1116.1,824 51×26] gap=5px：圓 [1123.1,830 14×14]
//   button.status-direct [290,824 81×26] p=0px 8px gap=4px：圖示 [298,830.5 13×13]
// 字（數字、「动作」）的寬照測試的字型，跟網頁端差一點：只比固定的像素（內距、間隔、圖示）與整排的位置。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/context_detail.dart';
import 'package:tap_code/logic/machine.dart';
import 'package:tap_code/pages/session/status_row.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'status_row_test.dart' show now, repo, windows;

const _shot = ValueKey('status-desktop');

/// 網頁端那一排的位置（畫面上的 CSS 像素）。
const _left = 382.9;
const _top = 824.0;
const _width = 786.2;

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 1280×860、滑鼠操作；狀態列擺在網頁端量到的位置（Positioned 給放大前的座標，上面再扣掉它自己的 margin-top 2）。
Widget _app({Brightness brightness = Brightness.light, bool direct = false, ({int cols, int rows})? size}) =>
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      // 截圖是整個畫面（放大之後的 CSS 像素，跟網頁端的參考圖同樣大小）。
      builder: (context, child) => RepaintBoundary(
        key: _shot,
        child: UiScale(
          touch: false,
          child: TapThemeScope(
            brightness: brightness,
            child: DefaultTextStyle.merge(
              style: const TextStyle(fontFamily: testSans),
              child: child!,
            ),
          ),
        ),
      ),
      home: Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).sessionBg,
          child: Stack(
            children: [
              Positioned(
                left: _left * desktopPx,
                top: (_top - 2) * desktopPx,
                width: _width * desktopPx,
                child: StatusRow(
                  git: repo,
                  projectName: 'web-app',
                  actions: true,
                  devices: (machines: 1, summary: '1 台设备连接此会话，这个页面正在输入'),
                  plugins: (loaded: true, active: 3),
                  overview: OverviewInfo.session(
                    agent: 'claude',
                    windows: windows,
                    model: 'Opus 5.5',
                    costUsd: 6.02,
                    now: now,
                  ),
                  machine: const MachineSummary(at: 1, cores: 4, cpu: 35, memory: (total: 100, used: 74)),
                  contextDetail: const ContextDetail(percent: 0, tokens: 900, window: 200000),
                  direct: direct,
                  size: size,
                  onLeaveDirect: () {},
                  onBranch: () {},
                  onChanges: () {},
                  onActions: () {},
                  onDevices: () {},
                  onPlugins: () {},
                  onOverview: () {},
                  onMachine: () {},
                  onContext: () {},
                ),
              ),
            ],
          ),
        ),
      ),
    );

Rect _rect(WidgetTester tester, Finder finder) => tester.getRect(finder);

Finder _button(String label) => find.bySemanticsLabel(label);

/// 某一顆按鈕裡的第幾個圖示（TapIconView）。
Rect _icon(WidgetTester tester, String label, [int index = 0]) =>
    _rect(tester, find.descendant(of: _button(label), matching: find.byType(TapIconView)).at(index));

Rect _text(WidgetTester tester, String label, String text) =>
    _rect(tester, find.descendant(of: _button(label), matching: find.text(text)));

const _branch = '分支：main';
const _changes = '改动：新增 3 行、删除 1 行';
const _actions = '项目动作';
const _devices = '1 台设备连接此会话，这个页面正在输入，查看设备';
const _plugins = '插件：3 个启用中';
const _machine = '本机：CPU 35% · 内存 74%，点击查看详情';
const _context = '上下文已用 0%，查看详情';
final _overview = RegExp('^整体状况：');

void main() {
  testWidgets('整排：上下 26、左右留 2，右邊那一組貼齊右緣；組裡隔 8', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(_app());
    await tester.pump();
    final branch = _rect(tester, _button(_branch));
    expect(branch.left, moreOrLessEquals(_left + 2, epsilon: 0.01));
    expect(branch.top, moreOrLessEquals(_top, epsilon: 0.01));
    expect(branch.height, moreOrLessEquals(26, epsilon: 0.01));
    final context = _rect(tester, _button(_context));
    expect(context.right, moreOrLessEquals(_left + _width - 2, epsilon: 0.01));
    // 左邊那一組：分支、改動、动作各隔 8（以前照觸控的數放大成 8.6）。
    final changes = _rect(tester, _button(_changes));
    final actions = _rect(tester, _button(_actions));
    expect(changes.left - branch.right, moreOrLessEquals(8, epsilon: 0.01));
    expect(actions.left - changes.right, moreOrLessEquals(8, epsilon: 0.01));
    // 右邊那一組：設備、插件、整体状况、本机、上下文各隔 8。
    final devices = _rect(tester, _button(_devices));
    final plugins = _rect(tester, _button(_plugins));
    final overview = _rect(tester, find.bySemanticsLabel(_overview));
    final machine = _rect(tester, _button(_machine));
    expect(plugins.left - devices.right, moreOrLessEquals(8, epsilon: 0.01));
    expect(overview.left - plugins.right, moreOrLessEquals(8, epsilon: 0.01));
    expect(machine.left - overview.right, moreOrLessEquals(8, epsilon: 0.01));
    expect(context.left - machine.right, moreOrLessEquals(8, epsilon: 0.01));
    for (final rect in [changes, actions, devices, overview, machine, context]) {
      expect(rect.height, moreOrLessEquals(26, epsilon: 0.01));
    }
    // 插件按鈕照字高（17.25 加上下 2）：35×21.3，在那一排裡上下置中。
    expect(plugins.height, moreOrLessEquals(21.25, epsilon: 0.1));
    expect(plugins.center.dy, moreOrLessEquals(_top + 13, epsilon: 0.05));
  });

  testWidgets('分支、动作：左右留 7（小箭頭那邊 5），圖示 13、小箭頭 11，間隔 4（手機上分支是 3）', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(_app());
    await tester.pump();
    for (final (label, text) in [(_branch, 'main'), (_actions, '动作')]) {
      final chip = _rect(tester, _button(label));
      final icon = _icon(tester, label);
      final caret = _icon(tester, label, 1);
      final name = _text(tester, label, text);
      expect(icon.left - chip.left, moreOrLessEquals(7, epsilon: 0.01), reason: label);
      expect(icon.width, moreOrLessEquals(13, epsilon: 0.01), reason: label);
      expect(icon.top, moreOrLessEquals(_top + 6.5, epsilon: 0.01), reason: label);
      expect(name.left - icon.right, moreOrLessEquals(4, epsilon: 0.01), reason: label);
      expect(caret.width, moreOrLessEquals(11, epsilon: 0.01), reason: label);
      expect(caret.top, moreOrLessEquals(_top + 7.5, epsilon: 0.01), reason: label);
      expect(caret.left - name.right, moreOrLessEquals(4, epsilon: 0.01), reason: label);
      expect(chip.right - caret.right, moreOrLessEquals(5, epsilon: 0.01), reason: label);
    }
  });

  testWidgets('改動：疊兩行的小字 10、行高 1、兩行之間 1，左右留 7', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(_app());
    await tester.pump();
    final chip = _rect(tester, _button(_changes));
    final added = _text(tester, _changes, '+3');
    final removed = _text(tester, _changes, '−1');
    // span.status-stack [471.5,826.5 12×21]：在 26 高的鈕裡上下置中，每行 10 高、兩行之間 1（b.is-add 826.5、b.is-del
    // 837.5）。Flutter 把行高取整數（放大前 9.29 排成 9），字照每一行的正中間比。
    expect(added.center.dy, moreOrLessEquals(_top + 2.5 + 5, epsilon: 0.01));
    expect(removed.center.dy, moreOrLessEquals(_top + 13.5 + 5, epsilon: 0.01));
    expect(chip.right - added.right, moreOrLessEquals(7, epsilon: 0.01));
    final font = tester
        .widget<Text>(find.descendant(of: _button(_changes), matching: find.text('+3')))
        .style!
        .fontSize!;
    expect(font * 14 / 13, moreOrLessEquals(10, epsilon: 0.001));
  });

  testWidgets('設備、整体状况、本机、上下文：內距 7，圖示 13、額度圈 16、細條 3×13 隔 2、圓 14', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(_app());
    await tester.pump();
    final devices = _rect(tester, _button(_devices));
    final screen = _icon(tester, _devices);
    expect(screen.left - devices.left, moreOrLessEquals(7, epsilon: 0.01));
    expect(screen.width, moreOrLessEquals(13, epsilon: 0.01));
    expect(_text(tester, _devices, '1').left - screen.right, moreOrLessEquals(4, epsilon: 0.01));

    final overview = _rect(tester, find.bySemanticsLabel(_overview));
    final quota = _rect(tester, find.descendant(of: find.bySemanticsLabel(_overview), matching: find.text('额度')));
    final ring = _rect(
      tester,
      find.descendant(of: find.bySemanticsLabel(_overview), matching: find.byType(CustomPaint)),
    );
    // 桌面寬度下額度圈前帶「额度」短前綴，與內距 7、間隔 4 對齊。
    expect(quota.left - overview.left, moreOrLessEquals(7, epsilon: 0.01));
    expect(ring.left - quota.right, moreOrLessEquals(4, epsilon: 0.01));
    expect(ring.width, moreOrLessEquals(16, epsilon: 0.01));
    expect(ring.top, moreOrLessEquals(_top + 5, epsilon: 0.01));
    final five = _rect(tester, find.descendant(of: find.bySemanticsLabel(_overview), matching: find.text('37%')));
    expect(five.left - ring.right, moreOrLessEquals(4, epsilon: 0.01));
    expect(overview.right - five.right, moreOrLessEquals(7, epsilon: 0.01));
    // 兩行（37%、30%）的中間照網頁端的 826.5、837.5 各加 5。
    expect(five.center.dy, moreOrLessEquals(_top + 7.5, epsilon: 0.01));
    expect(
      _rect(tester, find.descendant(of: find.bySemanticsLabel(_overview), matching: find.text('30%'))).center.dy,
      moreOrLessEquals(_top + 18.5, epsilon: 0.01),
    );

    final machine = _rect(tester, _button(_machine));
    final bars = find.descendant(of: _button(_machine), matching: find.byType(ClipRRect));
    final cpu = _rect(tester, bars.at(0));
    final memory = _rect(tester, bars.at(1));
    expect(cpu.left - machine.left, moreOrLessEquals(7, epsilon: 0.01));
    expect(cpu.width, moreOrLessEquals(3, epsilon: 0.01));
    expect(cpu.height, moreOrLessEquals(13, epsilon: 0.01));
    expect(cpu.top, moreOrLessEquals(_top + 6.5, epsilon: 0.01));
    expect(memory.left - cpu.right, moreOrLessEquals(2, epsilon: 0.01));
    final load = _text(tester, _machine, '35%');
    expect(load.left - memory.right, greaterThanOrEqualTo(4 - 0.01));
    expect(machine.right - load.right, moreOrLessEquals(7, epsilon: 0.01));

    final context = _rect(tester, _button(_context));
    final contextLabel = _text(tester, _context, '上下文');
    final pie = _rect(tester, find.descendant(of: _button(_context), matching: find.byType(CustomPaint)));
    // 桌面寬度下上下文圓前帶「上下文」短前綴，與內距 7、間隔 5 對齊。
    expect(contextLabel.left - context.left, moreOrLessEquals(7, epsilon: 0.01));
    expect(pie.left - contextLabel.right, moreOrLessEquals(5, epsilon: 0.01));
    expect(pie.width, moreOrLessEquals(14, epsilon: 0.01));
    expect(pie.top, moreOrLessEquals(_top + 6, epsilon: 0.01));
    expect(_text(tester, _context, '0%').left - pie.right, moreOrLessEquals(5, epsilon: 0.01));
  });

  testWidgets('直接鍵入：左右留 8、圖示 13、間隔 4，後面的分支照樣隔 8', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(_app(direct: true, size: (cols: 120, rows: 49)));
    await tester.pump();
    final direct = _rect(tester, _button('返回输入框'));
    final icon = _rect(tester, find.descendant(of: _button('返回输入框'), matching: find.byType(TapIconView)));
    expect(direct.height, moreOrLessEquals(26, epsilon: 0.01));
    expect(icon.left - direct.left, moreOrLessEquals(8, epsilon: 0.01));
    expect(icon.width, moreOrLessEquals(13, epsilon: 0.01));
    final text = _rect(tester, find.descendant(of: _button('返回输入框'), matching: find.byType(RichText)));
    expect(text.left - icon.right, moreOrLessEquals(4, epsilon: 0.01));
    expect(direct.right - text.right, moreOrLessEquals(8, epsilon: 0.01));
    expect(_rect(tester, _button(_branch)).left - direct.right, moreOrLessEquals(8, epsilon: 0.01));
  });

  for (final brightness in lightOnly) {
    testWidgets('截圖：電腦版狀態列（${brightness.name}）', (tester) async {
      await _desktop(tester);
      await tester.pumpWidget(_app(brightness: brightness));
      await tester.pump();
      await expectLater(find.byKey(_shot), matchesGoldenFile('goldens/status_row_desktop_${brightness.name}.png'));
    });
  }
}
