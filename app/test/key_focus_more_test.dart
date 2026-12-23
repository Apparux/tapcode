// 補完的鍵盤焦點測試（對應各按鈕與連結的 Tab 順序）：
// - 對話裡行內的檔案小膠囊（`code.md-file`）與連結（`a[href]`）：每一個都是 Tab 的一站，照出現的順序；檔案小膠囊 Enter、
//   空白鍵都打開，連結只認 Enter；外框照那一段字畫。
// - 目标那一行：Tab 移到、Enter 點開，再按 Tab 進面板裡的完成條件。
// - 提問表單的選項：每一個都停（網頁端是 role="radio" 的按鈕，不是一組 radio 輸入框），Enter 選。
// - 待發送清單：每一則的按鈕都停。
// - 對話縮圖：Tab 移到、Enter 打開；語意上有點擊的動作（VoiceOver 按得下）。
// - 外观的主題：一組 radio，只停選中的，方向鍵換主題、焦點跟著；範圍膠囊也是一組 radio（網頁端的輸入框是透明的，看不到框）；
//   上方的大分頁每一格都停。
// - 截圖：檔案小膠囊、連結、目标那一行、提問的選項、對話縮圖的外框（淺色、深色）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/pages/session/chat_images.dart';
import 'package:tap_code/pages/session/goal.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart';
import 'package:tap_code/ui/form.dart' show ModeTabs, ScopeChips;
import 'package:tap_code/ui/markdown.dart';

import 'approval_test.dart' show ask, card, Decided;
import 'goal_test.dart' show goal, evidence;
import 'golden_tones.dart';
import 'key_focus_screens_test.dart' show desktop, focusedName, rings, tab;
import 'queue_panel_test.dart' show message, panel;
import 'settings_test.dart' as settings show open;

/// 焦點的名稱（Markdown 裡的檔案小膠囊與連結沒有自己的語意節點，看焦點的標籤）。
String? _label() => FocusManager.instance.primaryFocus?.debugLabel;

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

/// 本機的主題清單（`GET /themes`）：倉庫的預設主題，claude、harness 裝好了（test/fixtures/theme_tokens.json）。
Object? _themes(String method, String path, Object? body) {
  if (method != 'GET' || path != '/themes') return null;
  final fixture = jsonDecode(File('test/fixtures/theme_tokens.json').readAsStringSync()) as Map<String, dynamic>;
  final themes = fixture['themes'] as Map<String, dynamic>;
  return {
    'folder': 'themes',
    'path': '/srv/themes',
    'apiVersion': 1,
    'themes': [
      for (final id in themes.keys.where((id) => id != 'default'))
        {
          'id': id,
          'group': 'default',
          'manifest': (themes[id] as Map)['manifest'],
          'installed': id == 'claude' || id == 'harness',
          'enabled': true,
          'problems': <String>[],
          'hash': 'h-$id',
        },
    ],
  };
}

/// 截一塊（[key] 那一塊的範圍）。
Future<void> _shot(WidgetTester tester, Key key, String name) =>
    expectLater(find.byKey(key), matchesGoldenFile('goldens/key_focus_$name.png'));

void main() {
  testWidgets('對話裡的檔案小膠囊與連結：照出現的順序都停；檔案 Enter、空白鍵打開，連結只認 Enter；滑鼠點了不畫框', (tester) async {
    final files = <String>[];
    final links = <String>[];
    await tester.pumpWidget(
      desktop(
        Center(
          child: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TapButton(label: '前面', onPressed: () {}),
                MarkdownView(
                  '看 `src/login.ts`，再看 [文档](https://example.com/docs) 与 `web/app.tsx`。\n\n'
                  '| 文件 | 说明 |\n| --- | --- |\n| `server/main.rs` | 入口 |',
                  onFile: files.add,
                  onLink: links.add,
                ),
                TapButton(label: '后面', onPressed: () {}),
              ],
            ),
          ),
        ),
      ),
    );
    expect(await tab(tester), '前面');
    await tab(tester);
    expect(_label(), 'markdown 第 1 个链接');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(files, ['src/login.ts']);
    await _key(tester, LogicalKeyboardKey.space);
    expect(files, ['src/login.ts', 'src/login.ts'], reason: '檔案小膠囊的空白鍵也打開');
    // 連結：空白鍵不打開（瀏覽器是捲動頁面），Enter 打開。
    await tab(tester);
    expect(_label(), 'markdown 第 2 个链接');
    await _key(tester, LogicalKeyboardKey.space);
    expect(links, isEmpty);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(links, ['https://example.com/docs']);
    await tab(tester);
    expect(_label(), 'markdown 第 3 个链接');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(files.last, 'web/app.tsx');
    // 表格裡的也停（另一段，接著走）。
    await tab(tester);
    expect(_label(), 'markdown 第 1 个链接');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(files.last, 'server/main.rs');
    expect(await tab(tester), '后面');
    // Shift+Tab 倒著回到表格裡的那一個、再回到段落的最後一個。
    await tab(tester, back: true);
    await tab(tester, back: true);
    expect(_label(), 'markdown 第 3 个链接');
  });

  for (final brightness in lightOnly) {
    testWidgets('對話裡的檔案小膠囊與連結的外框（${brightness.name}）', (tester) async {
      tester.view.physicalSize = const Size(900, 300);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      const shot = ValueKey('markdown');
      await tester.pumpWidget(
        desktop(
          brightness: brightness,
          Builder(
            builder: (context) => ColoredBox(
              color: TapTheme.colorsOf(context).bg,
              child: Align(
                alignment: Alignment.topLeft,
                child: RepaintBoundary(
                  key: shot,
                  child: ColoredBox(
                    color: TapTheme.colorsOf(context).bg,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: SizedBox(
                        width: 360,
                        child: MarkdownView(
                          '入口在 `web/src/App.tsx`，计划写在 [plan.md](file:///tmp/plan.md)。',
                          onFile: (_) {},
                          onLink: (_) {},
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tab(tester);
      expect(_label(), 'markdown 第 1 个链接');
      await _shot(tester, shot, 'markdown_file_${brightness.name}');
      await tab(tester);
      expect(_label(), 'markdown 第 2 个链接');
      await _shot(tester, shot, 'markdown_link_${brightness.name}');
    });
  }

  testWidgets('目标那一行：Tab 移到、Enter 點開，焦點留在那一行；再按 Tab 進面板，空白鍵勾選完成條件', (tester) async {
    final calls = <String>[];
    await tester.pumpWidget(
      desktop(
        Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: 640,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GoalBar(
                  goal: goal,
                  evidence: evidence,
                  onCheck: (id, done) => calls.add('勾 $id $done'),
                  onEdit: () => calls.add('编辑'),
                  onSend: () => calls.add('放进输入框'),
                  onResult: () => calls.add('交付卡'),
                ),
                TapButton(label: '后面', onPressed: () {}),
              ],
            ),
          ),
        ),
      ),
    );
    expect(await tab(tester), startsWith('目标'));
    expect(rings(tester), 1);
    await _key(tester, LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('iOS 与 Android 布局正常'), findsOneWidget, reason: 'Enter 點開面板');
    expect(focusedName(), startsWith('目标'), reason: '點開後焦點留在那一行（網頁端也是）');
    expect(await tab(tester), 'iOS 与 Android 布局正常', reason: 'Tab 接著進面板，不跳到下面的按鈕');
    await _key(tester, LogicalKeyboardKey.space);
    expect(calls, ['勾 c1 false']);
    expect(await tab(tester), '错误提示清楚');
  });

  testWidgets('提問表單的選項：每一個都停，Enter 選；外框跟著選項的圓角', (tester) async {
    tester.view.physicalSize = const Size(700, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final decided = <Decided>[];
    await tester.pumpWidget(desktop(card(ask, decided)));
    final seen = <String?>[];
    for (var i = 0; i < 12 && !seen.contains('导出'); i++) {
      seen.add(await tab(tester));
    }
    expect(seen, containsAllInOrder(['SQLite，单文件，部署简单', 'Postgres，功能完整，需要另外部署', '其他，自己写回答', '登录，账号与密码', '导出']));
    await _key(tester, LogicalKeyboardKey.enter);
    final node = tester.getSemantics(find.bySemanticsLabel('导出'));
    expect(node.flagsCollection.isChecked.toString(), endsWith('isTrue'), reason: 'Enter 選了「导出」');
  });

  testWidgets('待發送清單：每一則的按鈕都停，Enter 按下', (tester) async {
    final calls = <String>[];
    await tester.pumpWidget(desktop(panel([message('a', '好'), message('b', '再来')], calls)));
    final seen = [for (var i = 0; i < 6; i++) await tab(tester)];
    expect(seen, ['插入当前回合', '编辑', '删除', '插入当前回合', '编辑', '删除']);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(calls, ['remove b']);
  });

  testWidgets('對話縮圖：Tab 移到、Enter 打開；語意上有點擊的動作', (tester) async {
    final semantics = tester.ensureSemantics();
    final opened = <String>[];
    final png = File('test/fixtures/normal.png').readAsBytesSync();
    await tester.pumpWidget(
      desktop(
        Center(
          child: ChatImages(
            scope: 'b35',
            images: const [ChatImageRef(uuid: 'u1', src: 'shot.png')],
            load: (ref, {thumb = true}) async => Uint8List.fromList(png),
            onOpen: (ref) => opened.add(ref.src ?? ''),
          ),
        ),
      ),
    );
    for (var i = 0; i < 40 && find.byType(Image).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await tester.pump();
    }
    expect(await tab(tester), '查看图片');
    expect(rings(tester), 1);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(opened, ['shot.png']);
    final data = tester.getSemantics(find.bySemanticsLabel('查看图片')).getSemanticsData();
    expect(data.hasAction(SemanticsAction.tap), isTrue, reason: 'excludeSemantics 不再拿掉點擊');
    semantics.dispose();
  });

  testWidgets('外观的主題是一組 radio：只停選中的那一個，方向鍵換主題、焦點跟著；「主题商店」另外一站', (tester) async {
    await settings.open(tester, desktop: true, extra: _themes);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Claude'), findsOneWidget, reason: '預設主題列出來');
    expect(find.text('经典'), findsOneWidget, reason: '經典備選主題列出來');
    expect(find.text('Harness'), findsOneWidget, reason: '裝好的主題列出來');
    final seen = <String?>[];
    for (var i = 0; i < 30 && !seen.contains('Claude'); i++) {
      seen.add(await tab(tester));
    }
    expect(seen.last, 'Claude');
    expect(await tab(tester), '主题商店', reason: '沒選中的主題不停');
    expect(await tab(tester, back: true), 'Claude');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(focusedName(), '经典', reason: '方向鍵換到經典備選主題，焦點跟著');
    expect(rings(tester), 1);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(focusedName(), 'Harness', reason: '方向鍵跨到裝好的主題，焦點跟著');
    expect(rings(tester), 1);
    expect(await tab(tester), '主题商店');
  });

  testWidgets('範圍膠囊是一組 radio：只停選中的、方向鍵換，看不到框（網頁端的輸入框是透明的）；大分頁每一格都停', (tester) async {
    var scope = 'b';
    var mode = 'new';
    await tester.pumpWidget(
      desktop(
        StatefulBuilder(
          builder: (context, setState) => Center(
            child: SizedBox(
              width: 420,
              // 隔開一點：Flutter 照位置排 Tab 時，上下剛好相接的框有浮點誤差，會被算成同一排。
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 8,
                children: [
                  ModeTabs<String>(
                    label: '新会话或历史对话',
                    tabs: const [('new', '新会话'), ('history', '历史对话')],
                    value: mode,
                    onSelect: (next) => setState(() => mode = next),
                  ),
                  ScopeChips<String>(
                    label: '范围',
                    chips: const [('a', '甲'), ('b', '乙'), ('c', '所有目录')],
                    value: scope,
                    onSelect: (next) => setState(() => scope = next),
                  ),
                  TapButton(label: '后面', onPressed: () {}),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    expect(await tab(tester), '新会话');
    expect(await tab(tester), '历史对话');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(mode, 'history');
    expect(await tab(tester), '乙', reason: '範圍只停選中的');
    expect(rings(tester), 0, reason: '網頁端看不到框');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(scope, 'c');
    expect(focusedName(), '所有目录');
    expect(await tab(tester), '后面');
  });

  for (final brightness in lightOnly) {
    testWidgets('外框的樣子：目标那一行、提問的選項、對話縮圖（${brightness.name}）', (tester) async {
      tester.view.physicalSize = const Size(1280, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const shot = ValueKey('cards');
      final png = File('test/fixtures/normal.png').readAsBytesSync();
      await tester.pumpWidget(
        desktop(
          brightness: brightness,
          Builder(
            builder: (context) => ColoredBox(
              color: TapTheme.colorsOf(context).bg,
              child: RepaintBoundary(
                key: shot,
                child: ColoredBox(
                  color: TapTheme.colorsOf(context).bg,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: 640,
                        child: GoalBar(
                          goal: goal,
                          evidence: evidence,
                          onCheck: (_, _) {},
                          onEdit: () {},
                          onSend: () {},
                          onResult: () {},
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: ChatImages(
                          scope: 'b35-shot-${brightness.name}',
                          images: const [ChatImageRef(uuid: 'u2', src: 'shot.png')],
                          load: (ref, {thumb = true}) async => Uint8List.fromList(png),
                          onOpen: (_) {},
                        ),
                      ),
                      SizedBox(height: 440, child: card(ask, <Decided>[])),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 40 && find.byType(Image).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pump();
      }
      for (var i = 0; i < 3; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump();
      }
      expect(await tab(tester), startsWith('目标'));
      await _shot(tester, shot, 'goal_${brightness.name}');
      expect(await tab(tester), '查看图片');
      await _shot(tester, shot, 'thumb_${brightness.name}');
      final seen = <String?>[];
      for (var i = 0; i < 10 && focusedName() != 'Postgres，功能完整，需要另外部署'; i++) {
        seen.add(await tab(tester));
      }
      expect(focusedName(), 'Postgres，功能完整，需要另外部署', reason: '$seen');
      await _shot(tester, shot, 'ask_${brightness.name}');
    });
  }
}
