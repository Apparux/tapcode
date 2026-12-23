// 主題第三步的截圖（漸層與圖檔的底、毛玻璃、輸入卡的光圈、問候的漸層字；ui/theme_surface.dart）：
// - 液态玻璃（深色與浅色）：手機的首頁（沒聚焦、輸入卡聚焦時的彩虹光圈）、會話畫面、推入的一頁（面板後面的毛玻璃），電腦的會話
//   畫面與對話框（毛玻璃）。整個介面最底層是 --app-bg 的漸層（ThemeCanvas，跟 lib/main.dart 一樣包在最外面），會話區透明。
// - 構成（kinetic-constructivism）、Apple 风格：只寫顏色，照第一步的畫法；這一步只換了表面的畫法，畫面應該跟以前一樣。
// 跟網頁端量的參考圖並排比（app/tool/spec/measure.mjs 的 home、session、settings 情境加
// `PREFS='{"theme":"liquid-glass","themeVariants":{"liquid-glass":"dark"}}' TAG=liquid-glass THEME_CSS=0`）：表面的顏色與
// 漸層逐點比在 theme_paint_test.dart（差 2 以內），毛玻璃比整體觀感。網頁端的 theme.css（第五步）還沒套用，圓角、字級這類
// 長度是第二步，這裡的截圖照官方的。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/inspector.dart' show clearInspectorViews;
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/theme_images.dart';
import 'package:tap_code/state/themes.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/float_portal.dart';
import 'package:tap_code/ui/pet.dart';
import 'package:tap_code/ui/sheet.dart';
import 'package:tap_code/ui/theme_surface.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone;
import 'new_draft_test.dart' as home show DraftApi, FakeWorkspace, draft, loader;
import 'reconnect_test.dart' show FakeApi;

final _fixture = jsonDecode(File('test/fixtures/theme_tokens.json').readAsStringSync()) as Map<String, dynamic>;

ThemePack _pack(String id) => ThemePack(
  id: id,
  hash: 'test',
  build: checkTheme(id, ((_fixture['themes'] as Map)[id] as Map)['manifest'] as Map<String, dynamic>),
);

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

/// 截圖的範圍：整個畫面（含最底層的 --app-bg）。
final _shot = GlobalKey();

/// 跟 lib/main.dart 一樣的外層：介面縮放、偏好、主題（[pack] 的 [brightness] 那一套）、最底層的 ThemeCanvas、浮出層。
Widget _app(Widget home, ThemePack pack, Brightness brightness, {bool touch = true}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: touch,
    child: ViewPrefs(
      data: ViewPrefsData.defaults(touch: touch),
      child: TapThemeScope(
        brightness: brightness,
        pack: pack,
        harness: 'claude',
        child: RepaintBoundary(
          key: _shot,
          child: ThemeCanvas(
            child: DefaultTextStyle.merge(
              style: const TextStyle(fontFamily: testSans),
              child: FloatHost(child: child!),
            ),
          ),
        ),
      ),
    ),
  ),
  home: home,
);

Widget _screen({bool visible = false}) => SessionScreen(
  session: _session,
  space: _Space(FakeApi()),
  now: 10,
  waiting: 0,
  visible: visible,
  prefs: Prefs.memory(),
  onMenu: null,
  onMissing: (_) {},
);

Widget _draft() => home.draft(home.FakeWorkspace(api: home.DraftApi()), TextEditingController());

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 一頁（設定的「外观」那種）：面板的底（--panel-bg）後面是毛玻璃，看得到後面模糊的首頁。
Widget _page(BuildContext context) => ListView(
  padding: const EdgeInsets.all(16),
  children: [
    for (final line in ['主题', '深浅', '界面', '对话'])
      Container(
        height: 56,
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        alignment: Alignment.centerLeft,
        decoration: BoxDecoration(
          border: Border.all(color: TapTheme.colorsOf(context).border),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(line, style: TapText.sans(13, color: TapTheme.colorsOf(context).fg)),
      ),
  ],
);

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
    ThemeHost.shared.reset();
    ThemeImages.shared.debugReset();
  });

  for (final id in ['liquid-glass', 'kinetic-constructivism', 'apple-style']) {
    for (final brightness in Brightness.values) {
      final name = '${id}_${brightness.name}';
      group('主題「$id」（${brightness.name}）', () {
        testWidgets('手機：首頁', (tester) async {
          await phone(tester);
          await tester.pumpWidget(_app(_draft(), _pack(id), brightness));
          await tester.pumpAndSettle();
          await expectLater(find.byKey(_shot), matchesGoldenFile('goldens/glass_${name}_home.png'));
        });

        testWidgets('手機：會話畫面', (tester) async {
          await phone(tester);
          await tester.pumpWidget(_app(_screen(), _pack(id), brightness));
          await tester.pump(const Duration(milliseconds: 300));
          await expectLater(find.byKey(_shot), matchesGoldenFile('goldens/glass_${name}_session.png'));
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 11));
        });

        testWidgets('電腦：會話畫面', (tester) async {
          await _desktop(tester);
          await tester.pumpWidget(_app(_screen(), _pack(id), brightness, touch: false));
          await tester.pump(const Duration(milliseconds: 300));
          await expectLater(find.byKey(_shot), matchesGoldenFile('goldens/glass_${name}_desk.png'));
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 11));
        });
      });
    }
  }

  for (final brightness in Brightness.values) {
    final name = 'liquid-glass_${brightness.name}';
    group('液态玻璃的光圈與毛玻璃（${brightness.name}）', () {
      testWidgets('手機：首頁的輸入卡聚焦時沿著邊框一圈彩虹（400ms 淡入到 0.9）', (tester) async {
        await phone(tester);
        await tester.pumpWidget(_app(_draft(), _pack('liquid-glass'), brightness));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(CupertinoTextField).first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await expectLater(find.byKey(_shot), matchesGoldenFile('goldens/glass_${name}_focused.png'));
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
      });

      testWidgets('手機：推入的一頁，面板後面是毛玻璃', (tester) async {
        await phone(tester);
        await tester.pumpWidget(_app(_draft(), _pack('liquid-glass'), brightness));
        await tester.pumpAndSettle();
        final context = tester.element(find.byType(NewDraft));
        unawaited(showSheet<void>(context, title: '外观', builder: _page));
        await tester.pumpAndSettle();
        expect(find.text('外观'), findsOneWidget);
        await expectLater(find.byKey(_shot), matchesGoldenFile('goldens/glass_${name}_page.png'));
      });

      testWidgets('電腦：對話框，後面是毛玻璃', (tester) async {
        await _desktop(tester);
        await tester.pumpWidget(_app(_draft(), _pack('liquid-glass'), brightness, touch: false));
        await tester.pumpAndSettle();
        final context = tester.element(find.byType(NewDraft));
        unawaited(showSheet<void>(context, title: '外观', builder: _page));
        await tester.pumpAndSettle();
        expect(find.byType(PanelBackdrop), findsOneWidget);
        await expectLater(find.byKey(_shot), matchesGoldenFile('goldens/glass_${name}_dialog.png'));
      });
    });
  }
}
