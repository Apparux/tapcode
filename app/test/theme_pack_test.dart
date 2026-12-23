// 主題包在 App 裡的樣子與選用（lib/theme/theme_look.dart、lib/state/themes.dart、設定的「外观」與「主题商店」）：
// - 截圖：claude、harness 兩個主題在手機與電腦、淺色與深色畫同一批畫面（首頁、對話、設定的外观、電腦版的會話畫面），跟網頁端
//   選了同一個主題量的參考圖並排比顏色（app/tool/spec/measure.mjs 加 `PREFS='{"theme":"claude",…}'`）。
// - 套用：選著的主題能用時整個 App 照它畫（不能用、被卸載了照官方的「默认」）；只有一套深淺的主題一律用那一套；harness 的顏色
//   照現在看的 CLI；會話欄的一列（HarnessTheme）只換那一組寫的變數。
// - 選用：外观裡點主題、主題頁的「使用这个主题」、深淺與終端配色的切換都記成草稿，保存才換上；App 還沒套用的部分照實寫。
// 主題的資料是 test/fixtures/theme_tokens.json 裡的 theme.json（倉庫 themes/default/ 的原文）。
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/inspector.dart' show clearInspectorViews;
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/logic/themes.dart';
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/settings/theme_store.dart' show ThemePage, ThemeStorePage;
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/theme_styles.dart';
import 'package:tap_code/state/themes.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/harness_theme.dart';
import 'package:tap_code/ui/pet.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'conversation_test.dart' show Fixed, conversation, view;
import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone, wrap;
import 'new_draft_test.dart' as home show DraftApi, FakeWorkspace, draft, loader;
import 'reconnect_test.dart' show FakeApi;
import 'settings_test.dart' as settings show open, tapText;

final _fixture = jsonDecode(File('test/fixtures/theme_tokens.json').readAsStringSync()) as Map<String, dynamic>;

/// 預設主題的 theme.css 原文（test/fixtures/theme_css.json，由 tool/spec/theme-css.mjs 產生）。
final _css = {
  for (final MapEntry(:key, :value)
      in ((jsonDecode(File('test/fixtures/theme_css.json').readAsStringSync()) as Map)['themes'] as Map).entries)
    key as String: (value as Map)['css'] as String,
};

Map<String, dynamic> _manifest(String id) =>
    ((_fixture['themes'] as Map)[id] as Map)['manifest'] as Map<String, dynamic>;

/// 驗證過的主題包。
ThemePack _pack(String id) => ThemePack(id: id, hash: 'test', build: checkTheme(id, _manifest(id)));

/// 本機的主題清單（`GET /themes`）：倉庫的 7 個預設主題，[installed] 裡的裝好、啟用了。
Map<String, dynamic> _list({Set<String> installed = const {'claude', 'harness', 'liquid-glass'}}) => {
  'folder': 'themes',
  'path': '/srv/themes',
  'apiVersion': 1,
  'themes': [
    for (final id in (_fixture['themes'] as Map).keys.where((id) => id != 'default'))
      {
        'id': id,
        'group': 'default',
        'manifest': _manifest(id),
        'installed': installed.contains(id),
        'enabled': true,
        'problems': <String>[],
        'hash': 'h-$id',
      },
  ],
};

Object? _themes(String method, String path, Object? body) => method == 'GET' && path == '/themes' ? _list() : null;

final _session = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '跑一下测试',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  FakeApi get api => fake;
}

/// 電腦版的會話畫面（跟 desktop_layout_test 同一個畫面）。
Widget _desk(Brightness brightness) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: false,
    child: ViewPrefs(
      data: const ViewPrefsData.defaults(touch: false),
      child: TapThemeScope(brightness: brightness, child: child!),
    ),
  ),
  home: SessionScreen(
    session: _session,
    space: _Space(FakeApi()),
    now: 10,
    waiting: 0,
    visible: false,
    prefs: Prefs.memory(),
    onMenu: null,
    onMissing: (_) {},
  ),
);

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  setUpAll(() async {
    home.loader = ZhTwLoader(read: () => File('assets/zhtw/zhtw.json').readAsString());
    await home.loader.load();
  });
  setUp(() {
    Pet.debugRandom = () => math.Random(1);
    clearDraftCaches();
    clearInspectorViews();
    ThemeHost.shared.reset();
  });
  tearDown(() {
    Pet.debugRandom = null;
    TapThemeScope.debugPack = null;
    TapThemeScope.debugHarness = null;
    ThemeHost.shared.reset();
    ThemeStyles.shared.debugReset();
  });

  for (final id in ['claude', 'harness']) {
    for (final brightness in Brightness.values) {
      final name = '${id}_${brightness.name}';
      group('主題「$id」的截圖（${brightness.name}）', () {
        setUp(() {
          TapThemeScope.debugPack = _pack(id);
          TapThemeScope.debugHarness = 'claude';
        });

        testWidgets('手機：首頁', (tester) async {
          await phone(tester);
          await tester.pumpWidget(
            wrap(home.draft(home.FakeWorkspace(api: home.DraftApi()), TextEditingController()), brightness),
          );
          await tester.pumpAndSettle();
          await expectLater(find.byType(NewDraft), matchesGoldenFile('goldens/theme_${name}_home.png'));
        });

        testWidgets('手機：對話', (tester) async {
          await phone(tester);
          await tester.pumpWidget(wrap(view(Fixed(conversation)), brightness));
          await tester.pumpAndSettle();
          await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/theme_${name}_conversation.png'));
        });

        /// 在外观選這個主題與這一套深淺（即時自動保存，跟網頁端量的時候存的偏好一樣）。
        Future<void> choose(WidgetTester tester) async {
          await settings.tapText(tester, '外观');
          await tester.tap(find.bySemanticsLabel(id == 'claude' ? 'Claude' : 'Harness'));
          await tester.pumpAndSettle();
          await tester.tap(find.bySemanticsLabel(brightness == Brightness.dark ? '深色' : '浅色').first);
          await tester.pumpAndSettle();
        }

        testWidgets('手機：設定的外观（選著這個主題）', (tester) async {
          await settings.open(tester, brightness: brightness, extra: _themes);
          await choose(tester);
          await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/theme_${name}_appearance.png'));
        });

        testWidgets('電腦：會話畫面', (tester) async {
          await _desktop(tester);
          await tester.pumpWidget(_desk(brightness));
          await tester.pump(const Duration(milliseconds: 300));
          await expectLater(find.byType(SessionScreen), matchesGoldenFile('goldens/theme_${name}_desk.png'));
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 11));
        });

        testWidgets('電腦：設定的外观（選著這個主題）', (tester) async {
          await settings.open(tester, desktop: true, brightness: brightness, extra: _themes);
          await choose(tester);
          await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/theme_${name}_appearance_desk.png'));
        });
      });
    }
  }

  group('套用', () {
    /// 照偏好與清單套用（TapApp 的做法：lib/main.dart 的 appliedTheme、currentHarness）。
    Future<void> apply(WidgetTester tester, Prefs prefs, ThemeList list) async {
      final applied = appliedTheme(prefs, list);
      final schemes = applied.pack?.build.schemes ?? const <String>[];
      await tester.pumpWidget(
        TapThemeScope(
          variant: schemes.length == 1 ? schemes.single : applied.variant,
          pack: applied.pack,
          terminal: applied.terminal,
          harness: currentHarness(prefs),
          child: const SizedBox(),
        ),
      );
    }

    TapTheme theme(WidgetTester tester) => tester.widget<TapTheme>(find.byType(TapTheme));
    ThemeList list({Set<String> installed = const {'claude', 'harness', 'liquid-glass'}}) =>
        ThemeList.fromJson(_list(installed: installed));

    testWidgets('預設為內建 Claude（深淺跟隨系統、終端變色預設關），可切回備選经典或商店主題，失效主題回退預設 Claude', (tester) async {
      // 全新偏好預設套用內建 Claude、深淺跟隨系統、終端變色預設關閉。
      final fresh = Prefs.memory();
      expect(fresh.theme, defaultTheme);
      expect(fresh.themeVariants[defaultTheme], 'system');
      expect(terminalColorsOn(defaultTheme, fresh.terminalColors), isFalse);
      await apply(tester, fresh, const ThemeList());
      expect(theme(tester).look?.id, defaultTheme);
      expect(theme(tester).tones, isNull);
      expect(theme(tester).colors.termBg, TapColors.light.termBg);

      // 明確開啟 Claude 終端配色開關後，終端換成 Claude 配色。
      fresh.terminalColors = {'claude': true};
      await apply(tester, fresh, const ThemeList());
      expect(theme(tester).tones, isNotNull);

      // 切換為內建備選「经典」：套用原紫羅蘭預設主題。
      fresh.theme = officialTheme;
      await apply(tester, fresh, list());
      expect(theme(tester).look, isNull);
      expect(
        identical(theme(tester).colors, TapColors.light) || identical(theme(tester).colors, TapColors.dark),
        isTrue,
      );

      // 選用商店主題（Harness）有效時套用它，被卸載時回退為預設 Claude。
      final prefs = Prefs.memory({
        'theme': 'harness',
        'themeVariants': {'harness': 'light'},
      });
      await apply(tester, prefs, list());
      expect(theme(tester).look?.id, 'harness');
      await apply(tester, prefs, list(installed: const {'liquid-glass'}));
      expect(theme(tester).look?.id, defaultTheme);
    });

    testWidgets('深淺：Claude 沒選過預設跟隨系統；其餘主題沒選過照主題預設的', (tester) async {
      final prefs = Prefs.memory({
        'theme': 'claude',
        'themeVariants': {'claude': 'dark'},
      });
      await apply(tester, prefs, list());
      expect(theme(tester).dark, isTrue);
      expect(theme(tester).colors.bg.toARGB32(), 0xff141413);
      prefs.themeVariants = {...prefs.themeVariants}..remove('claude');
      // 未指定時 Claude 的深淺預設為跟隨系統（system）。
      expect(prefs.themeVariants['claude'], 'system');
      expect(appliedTheme(prefs, list()).variant, 'system');
    });

    testWidgets('harness：整個畫面照最近看的 CLI（沒看過照第一個 CLI）', (tester) async {
      final prefs = Prefs.memory({
        'theme': 'harness',
        'themeVariants': {'harness': 'light'},
      });
      await apply(tester, prefs, list());
      expect(theme(tester).colors.brandFill.toARGB32(), 0xffba5b3c);
      seeHarness(prefs, 'codex');
      expect(prefs.harness, 'codex');
      await apply(tester, prefs, list());
      expect(theme(tester).colors.brandFill.toARGB32(), 0xff3941ff);
      // 終端不是 harness：照最近看的那一個。
      seeHarness(prefs, 'shell');
      expect(prefs.harness, 'codex');
    });

    testWidgets('HarnessTheme：Codex 的那一列 --brand-fill 是 Codex 藍，--primary 照根元素的 Claude 橘；終端沒有 harness', (tester) async {
      TapColors? row;
      TapColors? shell;
      await tester.pumpWidget(
        TapThemeScope(
          brightness: Brightness.light,
          pack: _pack('harness'),
          harness: 'claude',
          child: Column(
            children: [
              HarnessTheme(
                agent: 'codex',
                child: Builder(
                  builder: (context) {
                    row = TapTheme.colorsOf(context);
                    return const SizedBox();
                  },
                ),
              ),
              HarnessTheme(
                agent: 'shell',
                child: Builder(
                  builder: (context) {
                    shell = TapTheme.colorsOf(context);
                    return const SizedBox();
                  },
                ),
              ),
            ],
          ),
        ),
      );
      expect(row!.brandFill.toARGB32(), 0xff3941ff);
      expect(row!.primary.toARGB32(), 0xffba5b3c);
      expect(shell!.brandFill.toARGB32(), 0xffba5b3c);
    });

    testWidgets('官方的「默认」：HarnessTheme 不換色（同一份顏色）', (tester) async {
      TapColors? row;
      await tester.pumpWidget(
        TapThemeScope(
          brightness: Brightness.light,
          child: HarnessTheme(
            agent: 'codex',
            child: Builder(
              builder: (context) {
                row = TapTheme.colorsOf(context);
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      expect(identical(row, TapColors.light), isTrue);
    });
  });

  group('選用', () {
    testWidgets('外观：內建 Claude 在前、备选「经典」其次，商店已裝主題在後；點了即時自動保存生效', (tester) async {
      final opened = await settings.open(tester, extra: _themes);
      await settings.tapText(tester, '外观');
      expect(find.bySemanticsLabel('Claude'), findsOneWidget);
      expect(find.bySemanticsLabel('经典'), findsOneWidget);
      expect(find.bySemanticsLabel('Harness'), findsOneWidget);
      expect(find.bySemanticsLabel('液态玻璃'), findsOneWidget);
      // 預設為 Claude；點選「经典」切為備選並即時寫入 prefs，不顯示底部保存列。
      await tester.tap(find.bySemanticsLabel('经典'));
      await tester.pumpAndSettle();
      expect(opened.prefs.theme, officialTheme);
      await tester.tap(find.bySemanticsLabel('深色').first);
      await tester.pumpAndSettle();
      expect(opened.prefs.theme, officialTheme);
      expect(opened.prefs.themeVariants[officialTheme], 'dark');
      expect(opened.prefs.themeVariants[defaultTheme], 'system');
    });

    testWidgets('外观：內建 Claude 預設跟隨系統與終端配色預設關，開啟終端配色即時自動保存生效', (tester) async {
      final opened = await settings.open(tester, extra: _themes);
      await settings.tapText(tester, '外观');
      expect(find.text('终端保持原生深色窗口'), findsOneWidget);
      // 打開終端配色開關：即時生效並記錄 {'claude': true}，不出現底部保存列。
      await tester.tap(find.text('终端配色'));
      await tester.pumpAndSettle();
      expect(opened.prefs.theme, defaultTheme);
      expect(opened.prefs.terminalColors, {'claude': true});
      expect(find.text('终端同步使用当前主题配色'), findsOneWidget);
    });

    testWidgets('主題頁：讀到 theme.css 之後照實寫出 App 還沒套用的部分（液态玻璃的掛勾都接上了，不寫）', (tester) async {
      // 主題的樣式檔讀好了（App 向本機的 /themes/<id>/files/theme.css 讀，見 state/theme_styles.dart）。
      for (final id in ['liquid-glass', 'stripe-style']) {
        ThemeStyles.shared.debugPut(id, 'h-$id', _css[id]!);
      }
      await settings.open(tester, extra: _themes);
      await settings.tapText(tester, '外观');
      await settings.tapText(tester, '主题商店');
      final row = find.descendant(of: find.byType(ThemeStorePage), matching: find.bySemanticsLabel('液态玻璃'));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(find.descendant(of: find.byType(ThemePage), matching: find.textContaining('此应用尚未套用这个主题')), findsNothing);
    });

    test('尚未套用的部分：照主題實際寫了什麼列', () {
      ThemeEntry entry(String id) =>
          ThemeEntry.fromJson({'id': id, 'manifest': _manifest(id), 'installed': true, 'enabled': true});
      expect(unappliedNote(entry('claude')), isNull);
      expect(unappliedNote(entry('harness')), isNull);
      // 圓角、字重、陰影與動畫第二步已套用，自帶的字體第四步已套用；theme.css 還沒讀到時不知道寫了哪些掛勾，不列。
      expect(unappliedParts(checkTheme('kinetic-constructivism', _manifest('kinetic-constructivism'))), isEmpty);
      expect(unappliedNote(entry('kinetic-constructivism')), isNull);
      expect(unappliedNote(entry('kinetic-constructivism'), web: true), '此应用尚未套用这个主题的以下部分：主题字体。网页版使用固定字体');
      final tokenFonts = ThemeEntry.fromJson({
        'id': 'token-fonts',
        'manifest': {
          ..._manifest('claude'),
          'id': 'token-fonts',
          'variants': {
            'light': {
              'tokens': {'--sans': 'serif', '--mono': 'monospace'},
            },
          },
        },
        'installed': true,
        'enabled': true,
      });
      expect(unappliedNote(tokenFonts, web: true), contains('主题字体。网页版使用固定字体'));
      // 讀到之後：構成的掛勾都接上了，只剩選中文字的顏色（Flutter 的選取換不了字色）。
      expect(
        unappliedParts(
          checkTheme(
            'kinetic-constructivism',
            _manifest('kinetic-constructivism'),
            css: _css['kinetic-constructivism'],
          ),
        ),
        ['选中文字的颜色'],
      );
      expect(
        unappliedNote(entry('kinetic-constructivism'), css: _css['kinetic-constructivism']),
        '此应用尚未套用这个主题的以下部分：选中文字的颜色。当前版本仅显示已支持的部分。',
      );
      // Stripe 风格的新会话頁的格線與淡光（`[data-part="draft"]`）已支援，不再列。
      for (final id in ['apple-style', 'liquid-glass', 'notion-style', 'stripe-style']) {
        expect(unappliedNote(entry(id), css: _css[id]), isNull, reason: id);
      }
    });
  });
}
