// 手機輸入卡把插件操作交給狀態列後，仍操作同一份草稿、選取與會話設定。
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/plugins.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/plugin_menu.dart';
import 'package:tap_code/pages/team/team_ops.dart';
import 'package:tap_code/plugins/composer_addons.dart';
import 'package:tap_code/plugins/lang_convert/composer_addon.dart';
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/plugins/lang_convert/sync.dart';
import 'package:tap_code/state/plugins.dart';
import 'package:tap_code/ui/option_menu.dart';

import 'login_test.dart' show wrap;
import 'plugins_fixture.dart';

void main() {
  late ZhTwLoader loader;
  setUpAll(() async {
    loader = ZhTwLoader(read: () => File('assets/zhtw/zhtw.json').readAsString());
    await loader.load();
  });
  setUp(zhSessionOverrides.clear);

  for (final width in [320.0, 390.0]) {
    testWidgets('手機 $width 審批模式只有圖示，模型與傳送完整留在卡內', (tester) async {
      tester.view.physicalSize = Size(width, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final text = TextEditingController(text: '检查布局');
      final focus = FocusNode();
      final addon = LangConvertAddon(
        ComposerContext(agent: 'codex', controller: text, focusNode: focus),
        loader: loader,
      );
      final mode = ValueNotifier('自动审批');
      final model = ValueNotifier('GPT-6.2');
      final sent = <String>[];
      await tester.pumpWidget(
        wrap(
          ListenableBuilder(
            listenable: Listenable.merge([mode, model]),
            builder: (context, _) => Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Composer(
                  agent: 'codex',
                  controller: text,
                  focusNode: focus,
                  canInput: true,
                  blocked: '',
                  busy: false,
                  working: true,
                  pending: false,
                  onSend: (value, _) async {
                    sent.add(value);
                    return true;
                  },
                  onQueue: (value) async {
                    sent.add(value);
                    return true;
                  },
                  onInterrupt: () {},
                  onSteer: (_) async => true,
                  lead: OptionChip(text: mode.value, label: '审批模式：${mode.value}', look: ChipLook.mode, onTap: () {}),
                  trail: OptionPair(
                    model: OptionChip(
                      text: model.value,
                      label: '模型：${model.value}',
                      look: ChipLook.model,
                      onTap: () {},
                    ),
                    effort: OptionChip(text: '极高', label: '思考强度：极高', look: ChipLook.effort, onTap: () {}),
                  ),
                  addons: [addon],
                  addonsInMenu: true,
                ),
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      expect(find.bySemanticsLabel('转为繁体'), findsNothing);
      expect(find.bySemanticsLabel('语言转换选项'), findsNothing);
      final modeRect = tester.getRect(find.bySemanticsLabel('审批模式：自动审批'));
      expect(modeRect.width, closeTo(32, 0.01));
      expect(find.text('自动审批'), findsNothing);
      mode.value = '手动';
      await tester.pump();
      expect(tester.getSize(find.bySemanticsLabel('审批模式：手动')).width, modeRect.width);
      final modelRect = tester.getRect(find.bySemanticsLabel('模型：GPT-6.2'));
      final sendRect = tester.getRect(find.bySemanticsLabel('加入队列'));
      expect(modelRect.left, greaterThan(modeRect.right));
      expect(sendRect.right, lessThan(width - 8));
      model.value = 'GPT-6.2 Pro Long Context 1000000';
      await tester.pump();
      expect(tester.getSize(find.bySemanticsLabel('审批模式：手动')).width, closeTo(32, 0.01));
      expect(tester.getRect(find.bySemanticsLabel('加入队列')).right, lessThan(width - 8));
      expect(tester.takeException(), isNull);
      await tester.tap(find.bySemanticsLabel('加入队列'));
      await tester.pump();
      expect(sent, ['检查布局']);
      await tester.pumpWidget(const SizedBox());
      addon.dispose();
      text.dispose();
      focus.dispose();
      mode.dispose();
      model.dispose();
    });
  }

  testWidgets('插件子選單沿用草稿選取、自動轉換與預覽設定，返回清單不切換插件', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final text = TextEditingController(text: '这个项目 代码')
      ..selection = const TextSelection(baseOffset: 0, extentOffset: 4);
    final focus = FocusNode();
    final addon = LangConvertAddon(
      ComposerContext(agent: 'codex', controller: text, focusNode: focus, sessionId: 'menu-test'),
      loader: loader,
    );
    final store = PluginStore(Api('http://fake', 't'))..list = PluginList.fromJson(defaultPluginList());
    await tester.pumpWidget(
      wrap(
        Focus(
          focusNode: focus,
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 300,
              child: PluginMenuList(store: store, addons: [addon], onManage: () {}),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    focus.requestFocus();
    await tester.pump();
    await tester.tap(find.text('语言转换'));
    await tester.pump();
    expect(find.text('发送前自动转为繁体'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('转为繁体'));
    await tester.pump();
    expect(text.text, '這個專案 代码');
    expect(text.selection, const TextSelection(baseOffset: 0, extentOffset: 4));
    expect(addon.note(tester.element(find.byType(PluginMenuList))), isNotNull);
    await tester.tap(find.text('发送前自动转为繁体'));
    await tester.pump();
    expect(zhSessionOverrides.of('menu-test'), isTrue);
    expect(await addon.prepareSend('检查代码'), '檢查程式碼');
    expect(addon.settings.preview, isFalse);
    await tester.tap(find.text('同步预览'));
    await tester.pump();
    expect(addon.settings.preview, isTrue);
    await tester.tap(find.text('同步预览'));
    await tester.pump();
    expect(addon.settings.preview, isFalse);
    await tester.tap(find.text('正式'));
    await tester.pump();
    expect(await addon.prepareSend('台湾优化'), '臺灣最佳化');
    await tester.tap(find.text('插件').first);
    await tester.pump();
    expect(find.text('管理插件'), findsOneWidget);
    expect(store.list!.plugins.firstWhere((entry) => entry.manifest.id == 'lang-convert').enabled, isTrue);
    await tester.pumpWidget(const SizedBox());
    addon.dispose();
    text.dispose();
    focus.dispose();
    store.dispose();
  });

  group('手機輸入卡出現插隊時模型與思考強度不蓋到按鈕', () {
    TeamMember leaderMember({String name = '统筹', String role = 'leader'}) => TeamMember.fromJson({
      'sessionId': 's-lead',
      'displayName': name,
      'role': role,
      'useWorktree': false,
      'sortOrder': 0,
      'agent': 'claude',
      'status': 'running',
      'liveState': 'running',
    });

    Future<void> pumpComposer(
      WidgetTester tester, {
      required Size viewport,
      required TextEditingController controller,
      required FocusNode focus,
      Widget? lead,
      required Widget trail,
      bool working = true,
      VoidCallback? onSteerTap,
    }) async {
      tester.view.physicalSize = viewport;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        wrap(
          Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Composer(
                agent: 'claude',
                controller: controller,
                focusNode: focus,
                canInput: true,
                blocked: '',
                busy: working,
                working: working,
                pending: false,
                onSend: (_, _) async => true,
                onQueue: (_) async => true,
                onInterrupt: () {},
                onSteer: (_) async {
                  onSteerTap?.call();
                  return true;
                },
                lead: lead,
                trail: trail,
                addonsInMenu: viewport.width <= 767,
              ),
            ),
          ),
          Brightness.dark,
        ),
      );
      await tester.pump();
    }

    void expectTrailNotOverlapping(WidgetTester tester, {required String rightAnchorLabel}) {
      final pairRect = tester.getRect(find.byType(OptionPair));
      final anchorRect = tester.getRect(find.bySemanticsLabel(rightAnchorLabel));
      final cardRect = tester.getRect(find.byType(Composer));
      expect(pairRect.right, lessThanOrEqualTo(anchorRect.left + 0.01));
      expect(anchorRect.right, lessThanOrEqualTo(cardRect.right + 0.01));
      for (final finder in [find.bySemanticsLabel(RegExp(r'^模型：')), find.bySemanticsLabel(RegExp(r'^思考强度：'))]) {
        if (finder.evaluate().isNotEmpty) {
          final r = tester.getRect(finder);
          expect(r.right, lessThanOrEqualTo(anchorRect.left + 0.01));
          expect(r.left, greaterThanOrEqualTo(pairRect.left - 0.01));
        }
      }
    }

    testWidgets('手機 390 團隊目標＋審批模式＋長模型與 Extra high：有草稿出現插隊時不重疊、無草稿時照常顯示', (tester) async {
      final text = TextEditingController(text: 'jjuj');
      final focus = FocusNode();
      var steered = false;
      addTearDown(() {
        text.dispose();
        focus.dispose();
      });

      final lead = Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          Flexible(
            child: TeamTargetBadge(member: leaderMember(), mentioned: false, onPick: (_) {}),
          ),
          OptionChip(text: '自动审批', compactLabel: '自动', label: '审批模式：自动审批', look: ChipLook.mode, onTap: () {}),
        ],
      );
      final trail = OptionPair(
        model: OptionChip(
          text: 'Claude Opus 4.6 (1M context)',
          label: '模型：Claude Opus 4.6 (1M context)',
          look: ChipLook.model,
          onTap: () {},
        ),
        effort: OptionChip(text: 'Extra high', label: '思考强度：Extra high', look: ChipLook.effort, onTap: () {}),
      );

      await pumpComposer(
        tester,
        viewport: const Size(390, 844),
        controller: text,
        focus: focus,
        lead: lead,
        trail: trail,
        onSteerTap: () => steered = true,
      );
      expect(tester.takeException(), isNull);
      expect(find.bySemanticsLabel('插入当前回合'), findsOneWidget);
      expectTrailNotOverlapping(tester, rightAnchorLabel: '插入当前回合');
      // 停止鍵仍完整留在輸入卡內，插隊可正常點擊。
      final cardRect = tester.getRect(find.byType(Composer));
      final stopRect = tester.getRect(find.bySemanticsLabel('中断（发送 Esc）'));
      expect(stopRect.right, lessThanOrEqualTo(cardRect.right));
      await tester.tap(find.bySemanticsLabel('插入当前回合'));
      await tester.pump();
      expect(steered, isTrue);

      // 清空草稿後「插队」消失：思考強度與模型照常顯示且不與停止鍵重疊。
      text.clear();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.bySemanticsLabel('插入当前回合'), findsNothing);
      expect(find.bySemanticsLabel('思考强度：Extra high'), findsOneWidget);
      expectTrailNotOverlapping(tester, rightAnchorLabel: '中断（发送 Esc）');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('手機 390 中等剩餘空間下 Extra high 在自己寬度內省略截斷，絕不蓋到插隊', (tester) async {
      final text = TextEditingController(text: '插入这段');
      final focus = FocusNode();
      addTearDown(() {
        text.dispose();
        focus.dispose();
      });

      // 給左側留出約 150px，使右側 OptionPair 分到約 50px（小於 Extra high 原寬但大於最小安全寬度）。
      final lead = SizedBox(
        width: 112,
        child: OptionChip(text: '自动审批', compactLabel: '自动', label: '审批模式：自动审批', look: ChipLook.mode, onTap: () {}),
      );
      final trail = OptionPair(
        model: OptionChip(text: 'Opus 5.5', label: '模型：Opus 5.5', look: ChipLook.model, onTap: () {}),
        effort: OptionChip(text: 'Extra high', label: '思考强度：Extra high', look: ChipLook.effort, onTap: () {}),
      );

      await pumpComposer(
        tester,
        viewport: const Size(390, 844),
        controller: text,
        focus: focus,
        lead: lead,
        trail: trail,
      );
      expect(tester.takeException(), isNull);
      expect(find.bySemanticsLabel('思考强度：Extra high'), findsOneWidget);
      final effortRect = tester.getRect(find.bySemanticsLabel('思考强度：Extra high'));
      final steerRect = tester.getRect(find.bySemanticsLabel('插入当前回合'));
      expect(effortRect.width, greaterThanOrEqualTo(38));
      expect(effortRect.right, lessThanOrEqualTo(steerRect.left + 0.01));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('手機 390 極窄團隊目標（長成員名＋自動編輯）與無 lead、電腦 1280 皆無溢位且版面正確', (tester) async {
      final text = TextEditingController(text: '测试插队');
      final focus = FocusNode();
      addTearDown(() {
        text.dispose();
        focus.dispose();
      });

      final trail = OptionPair(
        model: OptionChip(
          text: 'Opus 5.5',
          label: '模型：Opus 5.5',
          look: ChipLook.model,
          after: const FastModeIndicator(),
          onTap: () {},
        ),
        effort: OptionChip(text: 'Extra high', label: '思考强度：Extra high', look: ChipLook.effort, onTap: () {}),
      );

      // 1. 極長團隊目標＋自動編輯：右側按鈕仍全部留在輸入卡內，不拋 RenderFlex 溢位。
      final wideLead = Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          Flexible(
            child: TeamTargetBadge(
              member: leaderMember(name: '运维发布与审查主力', role: 'member'),
              mentioned: true,
              onPick: (_) {},
              onClear: () {},
            ),
          ),
          OptionChip(text: '自动编辑', compactLabel: '自动编辑', label: '审批模式：自动编辑', look: ChipLook.mode, onTap: () {}),
        ],
      );
      await pumpComposer(
        tester,
        viewport: const Size(390, 844),
        controller: text,
        focus: focus,
        lead: wideLead,
        trail: trail,
      );
      expect(tester.takeException(), isNull);
      expectTrailNotOverlapping(tester, rightAnchorLabel: '插入当前回合');
      expect(
        tester.getRect(find.bySemanticsLabel('中断（发送 Esc）')).right,
        lessThanOrEqualTo(tester.getRect(find.byType(Composer)).right),
      );

      // 2. 手機 390 無 lead：模型與思考強度同時顯示且不與插隊重疊。
      await pumpComposer(
        tester,
        viewport: const Size(390, 844),
        controller: text,
        focus: focus,
        lead: null,
        trail: trail,
      );
      expect(tester.takeException(), isNull);
      expect(find.bySemanticsLabel('模型：Opus 5.5'), findsOneWidget);
      expect(find.bySemanticsLabel('思考强度：Extra high'), findsOneWidget);
      expectTrailNotOverlapping(tester, rightAnchorLabel: '插入当前回合');

      // 3. 電腦 1280×860：左右與模型、思考強度皆完整顯示。
      await pumpComposer(
        tester,
        viewport: const Size(1280, 860),
        controller: text,
        focus: focus,
        lead: wideLead,
        trail: trail,
      );
      expect(tester.takeException(), isNull);
      expect(find.bySemanticsLabel('模型：Opus 5.5'), findsOneWidget);
      expect(find.bySemanticsLabel('思考强度：Extra high'), findsOneWidget);
      expectTrailNotOverlapping(tester, rightAnchorLabel: '插入当前回合');
      await tester.pumpWidget(const SizedBox());
    });
  });
}
