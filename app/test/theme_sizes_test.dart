// 主題第二步：主題能改的長度、字與動畫（lib/theme/theme_sizes.dart）、各種陰影與 inset 的那幾層（lib/theme/inset_shadow.dart）。
// - 解析與換算：CSS 的長度、字重、大小寫、時間與緩動；預設主題（構成、Notion、Apple、Stripe、液态玻璃）解出來的值；經 var() 引用
//   來的值照範圍與上限夾住；官方的值跟以前寫死的一樣（官方「默认」的畫面不變）。
// - 陰影：框外的與 inset 的分開，跟 Chromium 量的比（test/fixtures/theme_tokens.json，由 app/tool/spec/theme-tokens.mjs 量）。
// - 套用：換主題時整棵樹重建（圓角這類到處都讀的跟著換）、拆掉時換回官方的；inset 的陰影畫在框裡、框線下。
// - 截圖：構成（圓角是 0、按鈕 700 的字、氣泡外一圈線）、液态玻璃（上緣的 inset 亮線）、Notion（圓角 6、膠囊 6）、Stripe（引用的
//   內距 8）、Apple（問候 30）在手機與電腦、淺色與深色畫幾個畫面，跟網頁端選了同一個主題量的參考圖對照（measure.mjs 加
//   `PREFS='{"theme":"kinetic-constructivism",…}'`）。
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/inspector.dart' show clearInspectorViews;
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/themes.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/theme/theme_sizes.dart';
import 'package:tap_code/theme/token_specs.dart' show shadowTokens;
import 'package:tap_code/ui/controls.dart';
import 'package:tap_code/ui/jump_button.dart';
import 'package:tap_code/ui/pet.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'conversation_test.dart' show Fixed, conversation, view;
import 'css_value_test.dart' show distance;
import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone, wrap;
import 'new_draft_test.dart' as home show DraftApi, FakeWorkspace, draft, loader;
import 'reconnect_test.dart' show FakeApi;
import 'settings_test.dart' as settings show open, tapText;

final _fixture = jsonDecode(File('test/fixtures/theme_tokens.json').readAsStringSync()) as Map<String, dynamic>;

Map<String, dynamic> _manifest(String id) =>
    ((_fixture['themes'] as Map)[id] as Map)['manifest'] as Map<String, dynamic>;

/// 驗證過的主題包。
ThemePack _pack(String id) => ThemePack(id: id, hash: 'test', build: checkTheme(id, _manifest(id)));

ThemeMetrics _metrics(String id, {bool dark = false}) => metricsOf(_pack(id).look(dark: dark));

/// 一個只寫了幾個長度、字與動畫的主題包（不是倉庫裡的主題）。
ThemePack _probe(Map<String, String> tokens) => ThemePack(
  id: 'probe',
  hash: 'test',
  build: checkTheme('probe', {
    'id': 'probe',
    'name': '量测',
    'version': '1.0.0',
    'apiVersion': 1,
    'license': 'MIT',
    'variants': {
      'light': {'tokens': tokens},
    },
  }),
);

/// 會話裡有 Markdown 的一輪：標題、引用、清單、行內程式碼與程式碼區塊（引用的內距、標題的字重、各種圓角看得到）。
final _markdown = [
  UserEvent(uuid: 'u1', at: 1000, text: '整理一下这次的改动'),
  AssistantEvent(
    uuid: 'a1',
    at: 3000,
    text:
        '## 改动摘要\n\n> 主题的圆角、字重与阴影跟着走，官方的画面不变。\n\n- 圆角：`--radius-sm`\n- 字重：标题与按钮\n\n'
        '```ts\nconst radius = 8;\n```\n\n需要我继续吗？',
    model: 'claude-opus-5-5',
  ),
  TurnEvent(at: 3100, ms: 2100, cost: 0.0088),
];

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

/// 電腦版的會話畫面（跟 theme_pack_test 同一個畫面）。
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
  // 會話區的底可以是透明的（液态玻璃的 --session-bg）：後面鋪上 --app-bg 的單色（漸層是第三步），截圖才看得出深色的樣子。
  home: Builder(
    builder: (context) => ColoredBox(
      color: TapTheme.colorsOf(context).appBg,
      child: SessionScreen(
        session: _session,
        space: _Space(FakeApi()),
        now: 10,
        waiting: 0,
        visible: false,
        prefs: Prefs.memory(),
        onMenu: null,
        onMissing: (_) {},
      ),
    ),
  ),
);

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 讀圖上一點的顏色（[image] 是 RGBA）。
Color _pixel(ByteData data, int width, int x, int y) {
  final at = (y * width + x) * 4;
  return Color.fromARGB(data.getUint8(at + 3), data.getUint8(at), data.getUint8(at + 1), data.getUint8(at + 2));
}

/// 量的時候讀 TapSizes 的元件：const 的，換主題時只有整棵樹重建才會再讀一次。
class _Probe extends StatelessWidget {
  const _Probe();

  static final seen = <double>[];

  @override
  Widget build(BuildContext context) {
    seen.add(TapSizes.radiusSm);
    return const SizedBox();
  }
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
  });

  group('解析與換算', () {
    test('官方的值跟以前寫死的一樣（官方「默认」的畫面不變）', () {
      final official = ThemeMetrics.official;
      final lengths = official.lengths;
      expect(
        [lengths.radiusXs, lengths.radiusSm, lengths.radiusMd, lengths.radiusLg, lengths.radiusXl, lengths.radiusPill],
        [5, 8, 10, 12, 16, 999],
      );
      expect([lengths.focusRingWidth, lengths.focusRingOffset, lengths.greetingSize, lengths.quotePad], [2, 2, 24, 0]);
      expect(lengths.uiLetterSpacing, 0);
      expect(official.buttonWeight, FontWeight.w500);
      expect(official.headingWeight, FontWeight.w600);
      expect(official.buttonCase, TextCase.none);
      expect(sameCurve(official.ease, const Cubic(0.22, 1, 0.36, 1)), isTrue);
      expect(
        [official.fast, official.normal, official.panel],
        const [Duration(milliseconds: 150), Duration(milliseconds: 200), Duration(milliseconds: 280)],
      );
      // 沒有主題包時就是官方的那一份；TapSizes 讀的是它。
      expect(identical(metricsOf(null), official), isTrue);
      expect(TapSizes.radiusSm, 8);
      expect(sameCurve(tapEase, const Cubic(0.22, 1, 0.36, 1)), isTrue);
      // 官方的 inset 都是空的：BoxDecoration 照原樣（不包一層）。
      final box = BoxDecoration(color: TapColors.light.bg, boxShadow: TapShadows.light.shadowFloat);
      expect(identical(box.withInset(TapShadows.light.floatInset), box), isTrue);
      expect(identical(box.shadowed(TapShadows.light.cardShadow, TapShadows.light.cardInset), box), isTrue);
      expect(TapShadows.light.cardShadow.orNull, isNull);
    });

    test('CSS 的長度、字重、大小寫、時間與緩動', () {
      expect(cssLengthPx('0'), 0);
      expect(cssLengthPx('6px'), 6);
      expect(cssLengthPx('-0.5px'), -0.5);
      expect(cssLengthPx('1rem'), 16);
      expect(cssLengthPx('0.05em'), closeTo(0.8, 1e-9));
      expect(cssLengthPx('6'), isNull);
      expect(cssLengthPx('calc(1px + 2px)'), isNull);
      expect(cssFontWeight('700'), FontWeight.w700);
      expect(cssFontWeight('bold'), FontWeight.w700);
      expect(cssFontWeight('normal'), FontWeight.w400);
      expect(cssFontWeight('450'), isNull);
      expect(cssTextCase('uppercase'), TextCase.uppercase);
      expect(cssTextCase('small-caps'), isNull);
      expect(cssDuration('150ms'), const Duration(milliseconds: 150));
      expect(cssDuration('0.2s'), const Duration(milliseconds: 200));
      expect(cssDuration('200'), isNull);
      expect(sameCurve(cssEasing('ease')!, const Cubic(0.25, 0.1, 0.25, 1)), isTrue);
      expect(sameCurve(cssEasing('ease-in-out')!, const Cubic(0.42, 0, 0.58, 1)), isTrue);
      expect(identical(cssEasing('linear'), Curves.linear), isTrue);
      expect(sameCurve(cssEasing('cubic-bezier(0.16, 1, 0.3, 1)')!, const Cubic(0.16, 1, 0.3, 1)), isTrue);
      // x 要在 0 到 1 之間（CSS 照無效處理）。
      expect(cssEasing('cubic-bezier(1.2, 0, 0.3, 1)'), isNull);
      expect(TextCase.uppercase.apply('Save draft'), 'SAVE DRAFT');
      expect(TextCase.capitalize.apply('save the draft 保存'), 'Save The Draft 保存');
      expect(TextCase.lowercase.apply('OK'), 'ok');
      // 框裡面的圓角不小於 0（主題把圓角改成 0 時，扣掉框寬不會變成負的）。
      expect(innerRadius(12, 1), 11);
      expect(innerRadius(0, 1), 0);
    });

    test('預設主題的長度、字與動畫照它寫的', () {
      final kinetic = _metrics('kinetic-constructivism');
      final radii = kinetic.lengths;
      expect(
        [radii.radiusXs, radii.radiusSm, radii.radiusMd, radii.radiusLg, radii.radiusXl, radii.radiusPill],
        [0, 0, 0, 0, 0, 0],
      );
      expect([radii.focusRingWidth, radii.focusRingOffset], [3, 1]);
      expect(kinetic.buttonWeight, FontWeight.w700);
      expect(kinetic.headingWeight, FontWeight.w600);
      expect(sameCurve(kinetic.ease, const Cubic(0.16, 1, 0.3, 1)), isTrue);
      expect(_metrics('kinetic-constructivism', dark: true).buttonWeight, FontWeight.w700);

      final notion = _metrics('notion-style');
      expect([notion.lengths.radiusSm, notion.lengths.radiusPill, notion.lengths.radiusMd], [6, 6, 10]);
      expect([notion.lengths.focusRingOffset, notion.lengths.greetingSize], [1, 30]);
      expect(sameCurve(notion.ease, const Cubic(0.25, 0.1, 0.25, 1)), isTrue);

      final apple = _metrics('apple-style', dark: true);
      expect([apple.lengths.focusRingWidth, apple.lengths.focusRingOffset, apple.lengths.greetingSize], [3, 1, 30]);

      final stripe = _metrics('stripe-style');
      expect([stripe.lengths.quotePad, stripe.lengths.greetingSize, stripe.lengths.focusRingOffset], [8, 30, 1]);

      expect(_metrics('liquid-glass', dark: true).lengths.greetingSize, 28);
      // 沒動到這幾個的主題跟官方的一樣（同一份動畫、同一組長度）。
      expect(_metrics('claude'), ThemeMetrics.official);
      expect(_metrics('harness', dark: true), ThemeMetrics.official);
    });

    test('經 var() 引用來的值照範圍與上限夾住；字距、問候照 16px 換算 em、rem', () {
      final pack = _probe({
        '--radius-sm': '6px',
        // 引用圓角：6px 超過焦點外框的上限 4px。
        '--focus-ring-width': 'var(--radius-sm)',
        '--dur-panel': '600ms',
        // 引用 --dur-panel：600ms 超過 --dur 的上限 400ms（T-15）。
        '--dur': 'var(--dur-panel)',
        '--dur-fast': '0.1s',
        '--greeting-size': '2rem',
        '--ui-letter-spacing': '0.05em',
        '--button-transform': 'uppercase',
        '--heading-weight': '800',
        '--ease': 'ease-in-out',
      });
      expect(pack.build.usable, isTrue, reason: '${pack.build.problems}');
      final metrics = metricsOf(pack.look(dark: false));
      expect(metrics.lengths.radiusSm, 6);
      expect(metrics.lengths.focusRingWidth, 4);
      expect(metrics.panel, const Duration(milliseconds: 600));
      expect(metrics.normal, const Duration(milliseconds: 400));
      expect(metrics.fast, const Duration(milliseconds: 100));
      expect(metrics.lengths.greetingSize, 32);
      expect(metrics.lengths.uiLetterSpacing, closeTo(0.8, 1e-9));
      expect(metrics.buttonCase, TextCase.uppercase);
      expect(metrics.headingWeight, FontWeight.w800);
      expect(sameCurve(metrics.ease, const Cubic(0.42, 0, 0.58, 1)), isTrue);
      // 同一份樣子拿到同一份。
      expect(identical(metricsOf(pack.look(dark: false)), metrics), isTrue);
    });

    test('陰影：框外的與 inset 的分開放，跟 Chromium 量的一樣（每個色版差 2 以內）', () {
      for (final id in ['liquid-glass', 'kinetic-constructivism', 'apple-style', 'notion-style']) {
        final pack = _pack(id);
        for (final item in ((_fixture['themes'] as Map)[id] as Map)['cases'] as List) {
          final dark = item['scheme'] == 'dark';
          final look = pack.look(dark: dark, terminal: item['terminal'] as bool, harness: item['harness'] as String?);
          final expected = (item['root'] as Map)['shadows'] as Map<String, dynamic>;
          for (final token in shadowTokens) {
            final layers = [
              for (final layer in expected[token] as List? ?? const [])
                if (layer['inset'] == true) layer as Map<String, dynamic>,
            ];
            final ours = look.shadows.insetOf(token);
            final where = '$id ${item['scheme']} $token';
            expect(ours, hasLength(layers.length), reason: where);
            for (final (index, layer) in layers.indexed) {
              final shadow = ours[index];
              expect(
                shadow.offset,
                Offset((layer['x'] as num).toDouble(), (layer['y'] as num).toDouble()),
                reason: where,
              );
              expect(shadow.spreadRadius, (layer['spread'] as num).toDouble(), reason: where);
              expect(distance(shadow.color, layer['color'] as List), lessThanOrEqualTo(2), reason: where);
            }
          }
        }
      }
      // 液态玻璃（深色）：浮層、選單、輸入卡、按鈕、氣泡都有上緣那一道亮線；框外的那幾層裡沒有 inset 的。
      final glass = _pack('liquid-glass').look(dark: true).shadows;
      for (final inset in [
        glass.floatInset,
        glass.overlayInset,
        glass.composerInset,
        glass.buttonInset,
        glass.bubbleInset,
      ]) {
        expect(inset, hasLength(1));
        expect(inset.single.offset, const Offset(0, 1));
      }
      expect(glass.buttonShadow, isEmpty);
      expect(glass.bubbleShadow, hasLength(1));
      // 構成（淺色）：氣泡外面一圈 2 的深色線（擴散 2、不模糊）。
      final kinetic = _pack('kinetic-constructivism').look(dark: false).shadows;
      expect(kinetic.bubbleShadow.single.spreadRadius, 2);
      expect(kinetic.bubbleShadow.single.blurRadius, 0);
      expect(kinetic.bubbleShadow.single.color.toARGB32(), 0xff17130e);
    });
  });

  group('套用', () {
    testWidgets('換主題時整棵樹重建（沒有變的元件也跟著換圓角）；拆掉時換回官方的', (tester) async {
      _Probe.seen.clear();
      // 同一個元件（測試照 track-widget-creation 編譯，寫在不同地方的 const 不是同一個）：只有整棵樹重建才會再建一次。
      const probe = _Probe();
      await tester.pumpWidget(const TapThemeScope(brightness: Brightness.light, child: probe));
      expect(_Probe.seen.last, 8);
      await tester.pumpWidget(
        TapThemeScope(brightness: Brightness.light, pack: _pack('kinetic-constructivism'), child: probe),
      );
      expect(_Probe.seen.last, 0);
      expect(TapType.button, FontWeight.w700);
      await tester.pumpWidget(TapThemeScope(brightness: Brightness.light, pack: _pack('notion-style'), child: probe));
      expect(_Probe.seen.last, 6);
      // 同一個主題（另一份同樣的主題包）再建一次：樣子一樣，不必整棵重建。
      final count = _Probe.seen.length;
      await tester.pumpWidget(TapThemeScope(brightness: Brightness.light, pack: _pack('notion-style'), child: probe));
      expect(_Probe.seen.length, count);
      await tester.pumpWidget(const SizedBox());
      expect(TapSizes.radiusSm, 8);
      expect(TapType.button, FontWeight.w500);
    });

    testWidgets('inset 的陰影畫在框裡（padding box）、底色之上、框線之下', (tester) async {
      final key = GlobalKey();
      await tester.pumpWidget(
        Center(
          child: RepaintBoundary(
            key: key,
            child: SizedBox(
              width: 40,
              height: 20,
              child: DecoratedBox(
                decoration: insetBox(
                  BoxDecoration(
                    color: const Color(0xff000000),
                    border: Border.all(color: const Color(0xffff0000)),
                  ),
                  const [BoxShadow(color: Color(0xffffffff), offset: Offset(0, 1))],
                ),
              ),
            ),
          ),
        ),
      );
      final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
      final (data, width) = (await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        return (bytes!, image.width);
      }))!;
      // 最上面一列是框線（紅），框裡第一列是 inset 的亮線（白），再下面是底色（黑）。
      expect(_pixel(data, width, 20, 0), const Color(0xffff0000));
      expect(_pixel(data, width, 20, 1), const Color(0xffffffff));
      expect(_pixel(data, width, 20, 2), const Color(0xff000000));
      expect(_pixel(data, width, 20, 10), const Color(0xff000000));
      // 左右的框線照樣在最上面。
      expect(_pixel(data, width, 0, 10), const Color(0xffff0000));
    });

    testWidgets('有 inset 的那一塊：框外的陰影只畫在框外，半透明的底下不透出來；擴散時圓角照 CSS 加大', (tester) async {
      final key = GlobalKey();
      await tester.pumpWidget(
        Center(
          child: RepaintBoundary(
            key: key,
            child: ColoredBox(
              color: const Color(0xffffffff),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: SizedBox(
                  width: 40,
                  height: 20,
                  child: DecoratedBox(
                    decoration: insetBox(
                      const BoxDecoration(
                        color: Color(0x00000000),
                        boxShadow: [BoxShadow(color: Color(0xff000000), offset: Offset(0, 4))],
                      ),
                      const [BoxShadow(color: Color(0xffff0000), offset: Offset(0, 1))],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
      final (data, width) = (await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        return (bytes!, image.width);
      }))!;
      // 框裡（透明的底）照樣是後面的白，不是陰影的黑；框下面露出來的那 4 是陰影。
      expect(_pixel(data, width, 30, 25), const Color(0xffffffff));
      expect(_pixel(data, width, 30, 32), const Color(0xff000000));
      // 上緣那一道 inset 照樣在框裡。
      expect(_pixel(data, width, 30, 10), const Color(0xffff0000));
    });

    testWidgets('按鈕：字重、大小寫與陰影照主題；無障礙的名稱照原本的字', (tester) async {
      TapThemeScope.debugPack = _probe({
        '--button-weight': '700',
        '--button-transform': 'uppercase',
        '--button-shadow': '0 1px 2px rgb(0 0 0 / 0.3), inset 0 1px 0 rgb(255 255 255 / 0.7)',
        '--radius-sm': '3px',
        '--ui-letter-spacing': '1px',
      });
      await tester.pumpWidget(
        wrap(
          Center(
            child: TapButton(label: 'Save', onPressed: () {}),
          ),
          Brightness.light,
        ),
      );
      final text = tester.widget<Text>(find.descendant(of: find.byType(TapButton), matching: find.byType(Text)));
      expect(text.data, 'SAVE');
      expect(text.style!.fontWeight, FontWeight.w700);
      // 按鈕不繼承主題的字距（網頁端的 button 是 letter-spacing: normal）。
      expect(text.style!.letterSpacing, 0);
      expect(find.bySemanticsLabel('Save'), findsOneWidget);
      final box = tester.widget<Container>(
        find.descendant(of: find.byType(TapButton), matching: find.byType(Container)).first,
      );
      final decoration = box.decoration! as InsetDecoration;
      expect(decoration.box.borderRadius, BorderRadius.circular(3));
      expect(decoration.box.boxShadow, hasLength(1));
      expect(decoration.insets.single.offset, const Offset(0, 1));
      // 不是按鈕的字照主題的字距。
      expect(TapText.sans(13).letterSpacing, 1);
      expect(TapText.mono(13).letterSpacing, isNull);
    });

    testWidgets('滑過、按下這類小過渡照主題的 --dur-fast（以勾選框為例）；主題沒改時是官方的 150ms', (tester) async {
      Future<Duration> duration() async {
        await tester.pumpWidget(wrap(const Center(child: TapCheckBox(checked: true)), Brightness.light));
        final box = find.descendant(of: find.byType(TapCheckBox), matching: find.byType(AnimatedContainer));
        return tester.widget<AnimatedContainer>(box).duration;
      }

      expect(await duration(), const Duration(milliseconds: 150));
      TapThemeScope.debugPack = _probe({'--dur-fast': '90ms'});
      expect(await duration(), const Duration(milliseconds: 90));
    });

    testWidgets('出现、收起这类过渡照主题的 --dur（以「回到最新」为例）；主题没改时是官方的 200ms', (tester) async {
      Future<Duration> duration() async {
        await tester.pumpWidget(
          wrap(Center(child: JumpButton(shown: true, unread: false, onTap: () {})), Brightness.light),
        );
        final fade = find.descendant(of: find.byType(JumpButton), matching: find.byType(AnimatedOpacity));
        return tester.widget<AnimatedOpacity>(fade).duration;
      }

      expect(await duration(), const Duration(milliseconds: 200));
      TapThemeScope.debugPack = _probe({'--dur': '320ms'});
      expect(await duration(), const Duration(milliseconds: 320));
    });
  });

  // 量測用的主題（跟網頁端量的時候裝的那一個同一組值，不在倉庫的 themes/ 裡）：字距、按鈕大寫與粗細、卡片與按鈕的陰影（含
  // inset）、各種圓角、焦點外框、問候字級、引用內距、動畫時間。
  group('量測用的主題（字距、卡片的陰影、圓角）', () {
    setUp(() {
      TapThemeScope.debugPack = _probe({
        '--ui-letter-spacing': '1px',
        '--heading-weight': '800',
        '--button-weight': '700',
        '--button-transform': 'uppercase',
        '--card-shadow': '0 2px 6px rgb(0 0 0 / 0.2), inset 0 1px 0 rgb(255 0 0 / 0.9)',
        '--button-shadow': '0 1px 2px rgb(0 0 0 / 0.3)',
        '--bubble-shadow': '0 0 0 2px #17130e',
        '--radius-sm': '3px',
        '--radius-md': '0',
        '--radius-lg': '20px',
        '--radius-pill': '4px',
        '--focus-ring-width': '4px',
        '--focus-ring-offset': '0',
        '--greeting-size': '36px',
        '--quote-pad': '16px',
        '--ease': 'linear',
        '--dur-fast': '100ms',
        '--dur': '400ms',
        '--dur-panel': '600ms',
      });
    });

    testWidgets('手機：設定的外观', (tester) async {
      await settings.open(tester);
      await settings.tapText(tester, '外观');
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/theme2_probe_light_appearance.png'));
    });

    testWidgets('手機：對話（Markdown）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(view(Fixed(_markdown), markdown: true), Brightness.light));
      await tester.pumpAndSettle();
      await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/theme2_probe_light_markdown.png'));
    });
  });

  // 截圖：網頁端選了同一個主題的參考圖用 app/tool/spec/measure.mjs 量（PREFS、TAG），並排看圓角、字重、陰影。
  final shots = <(String, List<String>)>[
    ('kinetic-constructivism', ['home', 'conversation', 'markdown', 'desk', 'appearance']),
    ('liquid-glass', ['conversation', 'desk']),
    ('notion-style', ['desk', 'appearance']),
    ('stripe-style', ['markdown']),
    ('apple-style', ['home']),
  ];
  for (final (id, screens) in shots) {
    for (final brightness in Brightness.values) {
      final name = '${id.split('-').first}_${brightness.name}';
      group('主題「$id」的截圖（${brightness.name}）', () {
        setUp(() {
          TapThemeScope.debugPack = _pack(id);
          TapThemeScope.debugHarness = 'claude';
        });

        if (screens.contains('home')) {
          testWidgets('手機：首頁', (tester) async {
            await phone(tester);
            await tester.pumpWidget(
              wrap(home.draft(home.FakeWorkspace(api: home.DraftApi()), TextEditingController()), brightness),
            );
            await tester.pumpAndSettle();
            await expectLater(find.byType(NewDraft), matchesGoldenFile('goldens/theme2_${name}_home.png'));
          });
        }

        if (screens.contains('conversation')) {
          testWidgets('手機：對話', (tester) async {
            await phone(tester);
            await tester.pumpWidget(wrap(view(Fixed(conversation)), brightness));
            await tester.pumpAndSettle();
            await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/theme2_${name}_conversation.png'));
          });
        }

        if (screens.contains('markdown')) {
          testWidgets('手機：Markdown 的回覆（標題、引用、程式碼）', (tester) async {
            await phone(tester);
            await tester.pumpWidget(wrap(view(Fixed(_markdown), markdown: true), brightness));
            await tester.pumpAndSettle();
            await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/theme2_${name}_markdown.png'));
          });
        }

        if (screens.contains('desk')) {
          testWidgets('電腦：會話畫面', (tester) async {
            await _desktop(tester);
            await tester.pumpWidget(_desk(brightness));
            await tester.pump(const Duration(milliseconds: 300));
            await expectLater(find.byType(SessionScreen), matchesGoldenFile('goldens/theme2_${name}_desk.png'));
            await tester.pumpWidget(const SizedBox());
            await tester.pump(const Duration(seconds: 11));
          });
        }

        if (screens.contains('appearance')) {
          testWidgets('手機：設定的外观', (tester) async {
            await settings.open(tester, brightness: brightness);
            await settings.tapText(tester, '外观');
            await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/theme2_${name}_appearance.png'));
          });
        }
      });
    }
  }
}
