// 主題第五步：主題的掛勾樣式（theme.css）畫在元件上（lib/ui/theme_part.dart）。
// - 行為：按鈕按著時照主題縮放、圓角與框照主題換；受保護的畫面（ThemeProtected）照核心的樣子；官方的「默认」與沒有 theme.css
//   的主題什麼都不換；掛勾寫的 font-family 照主題自帶的字體（第四步載好的）。
// - 截圖：倉庫五個帶 theme.css 的主題（Apple、构成、液态玻璃、Notion、Stripe），手機的首頁（輸入卡、送出鍵、問候）、對話
//   （氣泡、Markdown 的連結、行內程式碼、引用與程式碼區塊）、設定的外观（按鈕、開關、分段選擇、小標題），電腦的工作區（會話欄、
//   標籤列、頂欄、輸入卡），淺色與深色。外層照 main.dart 包 TapFontScope：構成宣告的 Archivo、Space Mono 先登記好（測試用
//   解開的 TTF），掛勾的 font-family 照它們畫。跟網頁端選了同一個主題量的參考圖對照（app/tool/spec/measure.mjs 加 PREFS、TAG）。
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/inspector.dart' show clearInspectorViews;
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/rewind_menu.dart';
import 'package:tap_code/pages/workspace.dart' show WorkspacePage;
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/state/cli_menu_controller.dart' show MenuOpening, rewindCommand;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/theme_font_loader.dart';
import 'package:tap_code/state/theme_images.dart';
import 'package:tap_code/state/themes.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/theme/theme_fonts.dart';
import 'package:tap_code/ui/controls.dart';
import 'package:tap_code/ui/float_portal.dart' show FloatHost;
import 'package:tap_code/ui/option_menu.dart' show OptionItem, OptionMenu, optionMenuKey;
import 'package:tap_code/ui/pet.dart';
import 'package:tap_code/ui/theme_part.dart';
import 'package:tap_code/ui/theme_surface.dart' show ThemeCanvas;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'conversation_test.dart' show Fixed, view;
import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone, wrap;
import 'new_draft_test.dart' as home show DraftApi, FakeWorkspace, draft, loader;
import 'pages_fakes.dart' show PagesApi, PagesWorkspace, pagesNow, pagesSession;
import 'settings_test.dart' as settings show open, tapText;

final _fixture = jsonDecode(File('test/fixtures/theme_css.json').readAsStringSync()) as Map<String, dynamic>;

Map<String, dynamic> _theme(String id) => (_fixture['themes'] as Map<String, dynamic>)[id] as Map<String, dynamic>;

/// 驗證過、帶著 theme.css 的主題包（[css] 是 false 時不帶，比對「沒有掛勾樣式」的樣子）。
ThemePack _pack(String id, {bool css = true}) => ThemePack(
  id: id,
  hash: 'test',
  build: checkTheme(id, _theme(id)['manifest'], css: css ? _theme(id)['css'] as String : null),
);

/// 主題宣告的字體檔：woff2 換成解開的 TTF（Linux 的 flutter_tester 載不了 woff2，見 test/theme_fonts_test.dart）。
Future<Uint8List> _ttf(String theme, String hash, String path) async =>
    File('test/fixtures/theme_fonts/${path.split('/').last.replaceAll('.woff2', '.ttf')}').readAsBytesSync();

/// 主題 [id] 要的字體（[store] 沒給時照 ThemeFontLoader.shared）；沒宣告字體、沒改 --sans、--mono 的是 null。
ThemeFontRequest? _fonts(String id, Brightness brightness, {ThemeFontStore? store}) => themeFontRequest(
  _pack(id),
  manifest: _theme(id)['manifest'],
  variant: brightness.name,
  harness: 'claude',
  store: store ?? ThemeFontLoader.shared,
);

/// 照 lib/main.dart 把 TapFontScope 包在 [app]（MaterialApp）外面：設定是「系统」「系统等宽」（測試沒有系統字，照打包的 Inter、
/// Inconsolata，跟沒包時一樣），主題宣告的字體照 [id] 的。
Widget _withFonts(String id, Brightness brightness, Widget app, {ThemeFontStore? store}) => TapFontScope(
  ui: 'system',
  mono: 'system-mono',
  chat: 'ui',
  system: false,
  theme: _fonts(id, brightness, store: store),
  builder: (_) => app,
);

/// 不經伺服器的字體狀態（直接給載好、還在載入的字族）。
class _FontStore extends ChangeNotifier implements ThemeFontStore {
  _FontStore(this.fonts);

  ThemeFontSet fonts;

  @override
  ThemeFontSet fontsOf(ThemeFontRequest request) => fonts;

  void set(ThemeFontSet next) {
    fonts = next;
    notifyListeners();
  }
}

/// 會話裡有 Markdown 的一輪：連結、行內程式碼、引用、清單與程式碼區塊。
final _markdown = [
  UserEvent(uuid: 'u1', at: 1000, text: '整理一下这次的改动'),
  AssistantEvent(
    uuid: 'a1',
    at: 3000,
    text:
        '## 改动摘要\n\n改动见 [说明文档](https://example.com/docs)，入口是 `lib/main.dart`。\n\n'
        '> 主题的圆角、阴影跟着走，官方的画面不变。\n\n- 圆角：`--radius-sm`\n- 字重：标题与按钮\n\n'
        '```ts\nconst radius = 8;\n```\n\n需要我继续吗？',
    model: 'claude-opus-5-5',
  ),
  TurnEvent(at: 3100, ms: 2100, cost: 0.0088),
];

/// 電腦版的整個工作區（會話欄、標籤列、會話）：跟網頁端 desk 情境用的測試後端一樣，web-app 裡先開的 Claude Code
/// 與後開的終端（會話欄裡終端在上），作用中的是最近有輸出的 Claude Code。兩邊的列在同一個位置，逐點比得了。
Widget _workspace(Brightness brightness) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  // 跟 lib/main.dart 一樣的外層：最底層的 ThemeCanvas 畫 --app-bg（液态玻璃的會話欄、標籤列是半透明的，疊在它上面）。
  builder: (context, child) => UiScale(
    touch: false,
    child: ViewPrefs(
      data: const ViewPrefsData.defaults(touch: false),
      child: TapThemeScope(
        brightness: brightness,
        child: ThemeCanvas(
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamily: testSans),
            child: FloatHost(child: child!),
          ),
        ),
      ),
    ),
  ),
  home: WorkspacePage(
    workspace: PagesWorkspace(
      PagesApi({}),
      sessions: [
        pagesSession('shell', {
          'agent': 'shell',
          'title': 'web-app · 终端',
          'topic': null,
          'createdAt': pagesNow - 90000,
          'cli': {'state': 'idle', 'at': pagesNow - 90000},
          'activity': {'lastOutputAt': pagesNow - 90000},
        }),
        pagesSession('claude', {'createdAt': pagesNow - 120000}),
      ],
    ),
    prefs: Prefs.memory(),
  ),
);

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 一顆按鈕的外框（Container 的 decoration）。
Decoration _buttonDecoration(WidgetTester tester, String label) {
  final container = tester.widget<Container>(
    find.descendant(of: find.bySemanticsLabel(label), matching: find.byType(Container)).first,
  );
  return container.decoration!;
}

BorderRadiusGeometry? _radius(Decoration decoration) => switch (decoration) {
  BoxDecoration(:final borderRadius) => borderRadius,
  InsetDecoration(:final box) => box.borderRadius,
  _ => null,
};

Color? _color(Decoration decoration) => switch (decoration) {
  BoxDecoration(:final color) => color,
  InsetDecoration(:final box) => box.color,
  _ => null,
};

/// 構成加上一條改選單（掛勾 menu）的規則：構成自己只改選單的 :focus-visible（App 的選單容器不畫焦點框，看不出差別），另加金黃
/// 的底與圓角（構成的設計變數把圓角都設成 0），才看得出 CLI 的選單照核心的（受保護的畫面，S-09）。
ThemePack _menuPack() {
  const id = 'kinetic-constructivism';
  final css =
      "${_theme(id)['css']}\n:root[data-theme='$id'] [data-part='menu'] { background: #f4b301; border-radius: 12px; }\n";
  return ThemePack(
    id: id,
    hash: 'test',
    build: checkTheme(id, _theme(id)['manifest'], css: css),
  );
}

void main() {
  setUpAll(() async {
    home.loader = ZhTwLoader(read: () => File('assets/zhtw/zhtw.json').readAsString());
    await home.loader.load();
    // 構成宣告的 Archivo、Space Mono 先登記好（在真的時間裡等 FontLoader；元件測試的假時間裡等不到）。
    ThemeFontLoader.debugRead = _ttf;
    final request = _fonts('kinetic-constructivism', Brightness.light)!;
    var fonts = ThemeFontLoader.shared.fontsOf(request);
    for (var tries = 0; tries < 200 && fonts.pending.isNotEmpty; tries++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      fonts = ThemeFontLoader.shared.fontsOf(request);
    }
    expect(fonts.ready.keys.toSet(), {'archivo', 'space mono'});
  });
  tearDownAll(ThemeFontLoader.shared.debugReset);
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
  });

  group('行為', () {
    Widget button({String label = '保存', bool primary = false}) => Center(
      child: TapButton(label: label, primary: primary, onPressed: () {}),
    );

    testWidgets('官方的「默认」、沒有 theme.css 的主題：按鈕照核心的圓角', (tester) async {
      await tester.pumpWidget(wrap(button(), Brightness.light));
      expect(_radius(_buttonDecoration(tester, '保存')), BorderRadius.circular(TapSizes.radiusSm));
      TapThemeScope.debugPack = _pack('apple-style', css: false);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(wrap(button(), Brightness.light));
      expect(_radius(_buttonDecoration(tester, '保存')), isNot(BorderRadius.circular(999)));
    });

    testWidgets('Apple 风格：按鈕是膠囊形、細灰框；按著時縮到 0.98（transition 200ms）', (tester) async {
      TapThemeScope.debugPack = _pack('apple-style');
      await tester.pumpWidget(wrap(button(), Brightness.light));
      final decoration = _buttonDecoration(tester, '保存') as BoxDecoration;
      expect(decoration.borderRadius, BorderRadius.circular(999));
      expect((decoration.border! as Border).top.color, const Color(0xffd2d2d7));
      // 縮放畫在 PartEffects 裡面那一塊（按鈕的外框）上：量它在畫面上的寬。
      final frame = find
          .descendant(
            of: find.descendant(of: find.bySemanticsLabel('保存'), matching: find.byType(PartEffects)).first,
            matching: find.byType(Container),
          )
          .first;
      final width = tester.getRect(frame).width;
      final gesture = await tester.startGesture(tester.getCenter(find.bySemanticsLabel('保存')));
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.getRect(frame).width / width, closeTo(0.98, 0.001));
      await gesture.up();
      // 放手後跟著 Ticker 走的動畫，第一格是起點：先 pump() 一格再推時間。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.getRect(frame).width / width, closeTo(1, 0.001));
    });

    // 網頁端 MenuSheet.tsx 的 MenuPopover（`.option-menu.is-cli`）寫 data-protected：從膠囊彈出的 CLI 選單（OptionMenu 的
    // protect）、回退的動作選單（RewindMenu）照核心的樣子，一般的選項選單照主題的規則畫。設計變數照樣生效（底是 --panel-bg）。
    testWidgets('改了選單的主題（構成加上 menu 的規則）：一般的選項選單照主題畫，CLI 的選單照核心的', (tester) async {
      TapThemeScope.debugPack = _menuPack();
      await phone(tester);
      for (final protect in [false, true]) {
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(
          wrap(
            Center(
              child: OptionMenu(
                label: '模型',
                text: 'Opus',
                compact: true,
                protect: protect,
                value: 'opus',
                options: const [
                  OptionItem(value: 'opus', label: 'Opus'),
                  OptionItem(value: 'sonnet', label: 'Sonnet'),
                ],
                onSelect: (_) {},
              ),
            ),
            Brightness.light,
          ),
        );
        await tester.tap(find.bySemanticsLabel('模型：Opus'));
        await tester.pumpAndSettle();
        final box = find.byKey(optionMenuKey);
        final decoration = tester.widget<Container>(box).decoration!;
        final colors = TapTheme.colorsOf(tester.element(box));
        expect(PartScope.protectedOf(tester.element(box)), protect, reason: 'protect: $protect');
        if (protect) {
          // 核心的樣子：--panel-bg 的底、圓角照設計變數（構成是 0）。
          expect(_color(decoration), colors.panelBg);
          expect(_radius(decoration), BorderRadius.circular(TapSizes.radiusLg * 14 / 12));
          expect(_radius(decoration), BorderRadius.zero);
        } else {
          expect(_color(decoration)?.toARGB32(), 0xfff4b301);
          expect(_radius(decoration), BorderRadius.circular(12));
        }
      }
      // 回退的動作選單：沒有接掛勾 menu，外面包著 ThemeProtected（裡面以後接上的掛勾也照核心的）。
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        wrap(
          Center(
            child: RewindMenu(
              state: const MenuOpening(rewindCommand),
              agent: 'claude',
              onChoose: (_) {},
              onCancel: () {},
              onTerminal: () {},
              child: const SizedBox(width: 40, height: 40),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(PartScope.protectedOf(tester.element(find.byKey(rewindMenuKey))), isTrue);
    });

    testWidgets('受保護的畫面裡的按鈕照核心的樣子', (tester) async {
      TapThemeScope.debugPack = _pack('apple-style');
      await tester.pumpWidget(
        wrap(
          Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              TapButton(label: '一般', onPressed: () {}),
              ThemeProtected(
                child: TapButton(label: '确认', onPressed: () {}),
              ),
            ],
          ),
          Brightness.light,
        ),
      );
      expect(_radius(_buttonDecoration(tester, '一般')), BorderRadius.circular(999));
      expect(_radius(_buttonDecoration(tester, '确认')), BorderRadius.circular(TapSizes.radiusSm));
    });

    testWidgets('構成：按鈕 2px 的墨色框、字距 0.04em；深色是紙色的框', (tester) async {
      TapThemeScope.debugPack = _pack('kinetic-constructivism');
      await tester.pumpWidget(wrap(button(), Brightness.light));
      final light = _buttonDecoration(tester, '保存') as BoxDecoration;
      expect((light.border! as Border).top, const BorderSide(color: Color(0xff17130e), width: 2));
      final text = tester.widget<Text>(find.descendant(of: find.bySemanticsLabel('保存'), matching: find.byType(Text)));
      expect(text.style!.letterSpacing, closeTo(12.5357 * 0.04, 1e-6));
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(wrap(button(), Brightness.dark));
      final dark = _buttonDecoration(tester, '保存') as BoxDecoration;
      expect((dark.border! as Border).top.color, const Color(0xffefe9dc));
    });

    // MouseRegion(opaque: false) 的 hitTest 一律回 false：外層的 GestureDetector 收不到點擊，
    // 小框外層的 TapRegion 把點選項當成點在外面而收起（狀態小框的測試就這樣壞過）。
    testWidgets('掛勾不擋外層的命中：外層的 GestureDetector 收得到點擊，TapRegion 不當成點在外面', (tester) async {
      for (final pack in [null, 'apple-style']) {
        TapThemeScope.debugPack = pack == null ? null : _pack(pack);
        var taps = 0;
        var outside = 0;
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(
          wrap(
            Center(
              child: TapRegion(
                onTapOutside: (_) => outside++,
                child: GestureDetector(
                  onTap: () => taps++,
                  child: ThemePart(
                    part: 'popover',
                    builder: (context, part) => const SizedBox(
                      key: ValueKey('小框'),
                      width: 120,
                      height: 40,
                      child: ColoredBox(color: Color(0xff000000)),
                    ),
                  ),
                ),
              ),
            ),
            Brightness.light,
          ),
        );
        await tester.tap(find.byKey(const ValueKey('小框')));
        await tester.pump();
        expect(taps, 1, reason: pack ?? '默认');
        expect(outside, 0, reason: pack ?? '默认');
      }
    });

    testWidgets('構成：掛勾寫的 font-family 照主題自帶的字體（第四步），載好之前照清單後面的通用字體', (tester) async {
      TapThemeScope.debugPack = _pack('kinetic-constructivism');
      final loaded = ThemeFontLoader.shared.fontsOf(_fonts('kinetic-constructivism', Brightness.light)!);
      expect(loaded.ready.keys.toSet(), {'archivo', 'space mono'});
      final store = _FontStore(
        const ThemeFontSet(pending: {'archivo', 'space mono'}, declared: {'archivo', 'space mono'}),
      );
      Widget label(String part) => ThemePart(
        part: part,
        builder: (context, style) => Text(part, style: PartText.style(style, TapText.sans(13))),
      );
      await tester.pumpWidget(
        _withFonts(
          'kinetic-constructivism',
          Brightness.light,
          wrap(Column(children: [label('nav-label'), label('topbar-title'), label('time')]), Brightness.light),
          store: store,
        ),
      );
      String? family(String text) => tester.widget<Text>(find.text(text)).style!.fontFamily;
      // 還在載入：清單裡的 ui-monospace 接官方的等寬字（Inconsolata），-apple-system 接 Inter（跟瀏覽器先用後備的字一樣）。
      expect(family('nav-label'), TapFaces.inconsolata.family);
      expect(family('topbar-title'), TapFaces.inter.family);
      expect(family('time'), TapFaces.inconsolata.family);
      // 載好了：TapFontScope 讓整棵樹重建，標籤、時間換上 Space Mono，標題換上 Archivo（登記的名字照主題、雜湊與字族）。
      store.set(loaded);
      await tester.pump();
      expect(family('nav-label'), themeFamilyName('kinetic-constructivism', 'test', 'Space Mono'));
      expect(family('topbar-title'), themeFamilyName('kinetic-constructivism', 'test', 'Archivo'));
      expect(family('time'), themeFamilyName('kinetic-constructivism', 'test', 'Space Mono'));
      await tester.pumpWidget(const SizedBox());
    });
  });

  // 截圖：網頁端選了同一個主題的參考圖用 app/tool/spec/measure.mjs 量（PREFS、TAG），並排看底、框、圓角、陰影與字。
  // 只畫預設的主題（themes/default）；倉庫裡自己做的（视差滚动）另有下面新会话頁的截圖。
  for (final id in (_fixture['themes'] as Map).keys) {
    if (_theme(id)['group'] != 'default') continue;
    for (final brightness in Brightness.values) {
      final name = '${id.split('-').first}_${brightness.name}';
      group('主題「$id」的掛勾樣式截圖（${brightness.name}）', () {
        setUp(() {
          TapThemeScope.debugPack = _pack(id);
          TapThemeScope.debugHarness = 'claude';
        });

        testWidgets('手機：首頁', (tester) async {
          await phone(tester);
          await tester.pumpWidget(
            _withFonts(
              id,
              brightness,
              wrap(home.draft(home.FakeWorkspace(api: home.DraftApi()), TextEditingController()), brightness),
            ),
          );
          await tester.pumpAndSettle();
          await expectLater(find.byType(NewDraft), matchesGoldenFile('goldens/theme5_${name}_home.png'));
        });

        testWidgets('手機：對話（氣泡、Markdown）', (tester) async {
          await phone(tester);
          await tester.pumpWidget(_withFonts(id, brightness, wrap(view(Fixed(_markdown), markdown: true), brightness)));
          await tester.pumpAndSettle();
          await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/theme5_${name}_markdown.png'));
        });

        testWidgets('電腦：工作區（會話欄、標籤列、會話）', (tester) async {
          await _desktop(tester);
          await tester.pumpWidget(_withFonts(id, brightness, _workspace(brightness)));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          // 截整個 MaterialApp：電腦版照 14/13 放大到 1280×860，跟網頁端的參考圖一個像素對一個像素。
          await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/theme5_${name}_desk.png'));
          await tester.pumpWidget(const SizedBox());
          // 會話串流連線的逾時（10 秒）走完。
          await tester.pump(const Duration(seconds: 11));
        });

        testWidgets('手機：設定的外观', (tester) async {
          await settings.open(tester, brightness: brightness, around: (app) => _withFonts(id, brightness, app));
          await settings.tapText(tester, '外观');
          await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/theme5_${name}_appearance.png'));
        });
      });
    }
  }

  // 新会话頁（掛勾 draft）：Stripe 风格的格線與淡光、视差滚动的星空（深色）與白雲（淺色）。跟 lib/main.dart 一樣最底層畫
  // --app-bg，工作區沒有會話時打開新会话頁（電腦是會話欄加標籤列，手機是標題列），跟網頁端選了同一個主題的新会话頁
  // （tool/spec/measure.mjs 的 home 情境加 NEW=1、PREFS、TAG，或 tool/spec/theme-app.mjs 的 SHOTS 加 PHONE=402x874；電腦
  // 1280×860、手機 402×874）並排看。招呼照固定的時刻。视差滚动最底下的三層山脊是整個工作區的掛勾 app。
  for (final id in const ['stripe-style', 'parallax-sections']) {
    for (final brightness in Brightness.values) {
      for (final desktop in const [false, true]) {
        final name = '${id.split('-').first}_${desktop ? 'desk' : 'phone'}_${brightness.name}';
        testWidgets('新会话頁的掛勾 draft：$id ${desktop ? '電腦' : '手機'}（${brightness.name}）', (tester) async {
          TapThemeScope.debugPack = _pack(id);
          TapThemeScope.debugHarness = 'claude';
          await _themeAssets(tester, id);
          if (desktop) {
            await _desktop(tester);
          } else {
            tester.view.physicalSize = const Size(402, 874);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.reset);
          }
          await withClock(Clock.fixed(DateTime(2026, 11, 25, 15)), () async {
            await tester.pumpWidget(_withFonts(id, brightness, _draftPage(brightness, desktop: desktop)));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
          });
          await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/theme_draft_$name.png'));
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 11));
        });
      }
    }
  }

  // 設定頁的卡片（掛勾 card）：视差滚动的淡玻璃（深色透一點白、淺色是半透明的白）。從沒有會話的工作區打開設定（手機從會話欄
  // 的「设置」推入一頁，電腦是對話框），後面照 lib/main.dart 是 --app-bg 與山脊；跟網頁端的設定頁（tool/spec/theme-app.mjs 的
  // SHOTS 加 PHONE=402x874）並排看。
  for (final brightness in Brightness.values) {
    for (final desktop in const [false, true]) {
      final name = 'parallax_${desktop ? 'desk' : 'phone'}_${brightness.name}';
      testWidgets('設定頁的掛勾 card：parallax-sections ${desktop ? '電腦' : '手機'}（${brightness.name}）', (tester) async {
        const id = 'parallax-sections';
        TapThemeScope.debugPack = _pack(id);
        TapThemeScope.debugHarness = 'claude';
        await _themeAssets(tester, id);
        if (desktop) {
          await _desktop(tester);
        } else {
          tester.view.physicalSize = const Size(402, 874);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
        }
        await withClock(Clock.fixed(DateTime(2026, 11, 25, 15)), () async {
          await tester.pumpWidget(_withFonts(id, brightness, _draftPage(brightness, desktop: desktop)));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          if (!desktop) {
            await tester.tap(find.bySemanticsLabel('查看会话'));
            for (var i = 0; i < 12; i++) {
              await tester.pump(const Duration(milliseconds: 50));
            }
          }
          await tester.tap(find.bySemanticsLabel('设置').first);
          for (var i = 0; i < 16; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
        });
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/theme_card_$name.png'));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 11));
      });
    }
  }
}

final _draftFixture = jsonDecode(File('test/fixtures/theme_draft.json').readAsStringSync()) as Map<String, dynamic>;
final _appFixture = jsonDecode(File('test/fixtures/theme_app.json').readAsStringSync()) as Map<String, dynamic>;

/// 主題的圖檔（视差滚动的星空、白雲與山脊）先解碼好放進去：draft 的在 theme_draft.json，app 的在 theme_app.json。
Future<void> _themeAssets(WidgetTester tester, String id) async {
  for (final fixture in [_draftFixture, _appFixture]) {
    final assets = fixture['assets'][id] as Map<String, dynamic>? ?? const {};
    for (final MapEntry(key: path, value: svg) in assets.entries) {
      final decoded = await tester.runAsync(
        () => decodeThemeImage(Uint8List.fromList(utf8.encode(svg as String)), svg: true),
      );
      ThemeImages.shared.debugPut(id, './$path', decoded!);
    }
  }
  addTearDown(ThemeImages.shared.debugReset);
}

/// 沒有會話的工作區（打開的是新会话頁），外層照 lib/main.dart：最底層的 ThemeCanvas 畫 --app-bg（视差滚动的會話區是透明的，
/// 星空、白雲疊在它上面）。
Widget _draftPage(Brightness brightness, {required bool desktop}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: !desktop,
    child: ViewPrefs(
      data: ViewPrefsData.defaults(touch: !desktop),
      child: TapThemeScope(
        brightness: brightness,
        child: ThemeCanvas(
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamily: testSans),
            child: FloatHost(child: child!),
          ),
        ),
      ),
    ),
  ),
  home: WorkspacePage(workspace: PagesWorkspace(PagesApi({})), prefs: Prefs.memory()),
);
