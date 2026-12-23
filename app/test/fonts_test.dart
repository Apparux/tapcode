// 字體（lib/theme/fonts.dart）：設定選的介面、等寬、對話字體各自怎麼畫，換了之後整個 App 跟著換（TapFontScope 讓整棵樹
// 重建一次），終端的格子照新的等寬字體算。打包的字型由 tool/fonts/build.py 產生，這裡核對產出與清單對得上。
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/view_prefs.dart' show fonts;
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/theme/font_data.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'login_test.dart' show phone, wrap;
import 'terminal_view_test.dart' show bytes, demo, shot, stage;

/// 建的時候讀 TapText 的元件（像到處都在用的 TapText.sans）：自己不知道字體換了，要靠 TapFontScope 讓它重建。
class _Reads extends StatelessWidget {
  const _Reads(this.seen);

  final List<(String, String)> seen;

  @override
  Widget build(BuildContext context) {
    seen.add((TapText.sans(13).fontFamily!, TapText.mono(13).fontFamily!));
    return Text('样字', style: TapText.sans(13));
  }
}

void main() {
  test('網頁固定字型不受舊偏好與主題字型影響，原生仍可選擇', () {
    expect(FontChoices.of(ui: 'geist', mono: 'fira', chat: 'serif', system: false, web: true), FontChoices.defaults);
    final native = FontChoices.of(ui: 'geist', mono: 'fira', chat: 'serif', system: false, web: false);
    expect((native.ui.family, native.mono.family, native.chat.family), ('Geist', 'FiraCode', 'NotoSerifSC'));
  });
  group('照設定的 id 挑字型', () {
    test('打包的字體各有自己的字型；「系统」只有 iOS、macOS 的原生版用系統字，其他照 Inter 與 Inconsolata', () {
      expect(faceFor('inter', system: false).family, 'Inter');
      expect(faceFor('geist', system: false).family, 'Geist');
      expect(faceFor('plex-sans', system: true).family, 'IBMPlexSans');
      expect(faceFor('serif', system: false).family, 'NotoSerifSC');
      expect(faceFor('jetbrains', system: false), const TapFace('JetBrainsMono', mono: true));
      expect(faceFor('maple', system: false).family, 'MapleMono');
      expect(faceFor('inconsolata', system: false), TapFaces.inconsolata);
      expect(faceFor('system', system: false), TapFaces.inter);
      expect(faceFor('system-mono', system: false), TapFaces.inconsolata);
      expect(faceFor('system', system: true), TapFaces.appleSans);
      expect(faceFor('system-mono', system: true), TapFaces.appleMono);
      // 不認得的照那一欄的預設。
      expect(faceFor('不认识', system: false), TapFaces.inter);
      expect(faceFor('不认识', system: false, mono: true), TapFaces.inconsolata);
    });

    test('三欄：介面不能是宋體、等寬只能是等寬字體，對話的「跟随界面」照介面', () {
      final picked = FontChoices.of(ui: 'geist', mono: 'fira', chat: 'ui', system: false);
      expect((picked.ui.family, picked.mono.family, picked.chat.family), ('Geist', 'FiraCode', 'Geist'));
      final serif = FontChoices.of(ui: 'serif', mono: 'geist', chat: 'serif', system: true);
      expect((serif.ui, serif.mono, serif.chat.family), (TapFaces.appleSans, TapFaces.inconsolata, 'NotoSerifSC'));
      final chatMono = FontChoices.of(ui: 'system', mono: 'inconsolata', chat: 'maple', system: false);
      expect((chatMono.chat.family, chatMono.chat.mono), ('MapleMono', true));
      expect(FontChoices.of(ui: 'system', mono: 'inconsolata', chat: 'ui', system: false), FontChoices.defaults);
    });

    test('樣式：可變的 Inconsolata 另給粗細，其他是各粗細的靜態檔；中文接思源黑體（系統字交給系統照語系補字）', () {
      final inconsolata = TapFaces.inconsolata.style(12, height: 18, weight: FontWeight.w600);
      expect(inconsolata.fontVariations, [const FontVariation('wght', 600)]);
      expect(inconsolata.fontFamilyFallback, ['NotoSansSC']);
      expect(inconsolata.height, 1.5);
      final jetbrains = faceFor('jetbrains', system: false).style(12, weight: FontWeight.w600);
      expect((jetbrains.fontVariations, jetbrains.fontWeight), (null, FontWeight.w600));
      // 不列後備字型：英文要落到系統預設的 SF Pro，列了蘋方整段英文都會用蘋方畫。
      expect(TapFaces.appleSans.style(13).fontFamilyFallback, isEmpty);
      expect(TapFaces.appleMono.style(13).fontFamilyFallback, ['Menlo', 'PingFang SC']);
      // 終端裡關掉連字的那幾種。
      expect(
        [
          for (final id in ['fira', 'jetbrains', 'maple', 'geist-mono', 'inconsolata'])
            faceFor(id, system: false).ligatures,
        ],
        [true, true, true, false, false],
      );
    });

    test('網頁端清單裡的字體都打包了：每一種的字型檔、授權都在，等寬的都有一格的量法', () {
      for (final font in fonts) {
        if (font.id == 'system' || font.id == 'system-mono') continue;
        final face = faceFor(font.id, system: false);
        expect(face.mono, font.kind == 'mono', reason: font.id);
        if (face.mono) expect(face.metrics, isNotNull, reason: font.id);
        final files = lazyFonts[face.family];
        if (files == null) {
          // 預設的三套列在 pubspec.yaml 的 fonts。
          expect(['Inter', 'Inconsolata'], contains(face.family));
          continue;
        }
        for (final file in [...files, '${face.family}-OFL.txt']) {
          expect(File('assets/fonts/extra/$file').existsSync(), isTrue, reason: file);
        }
      }
      expect(File('pubspec.yaml').readAsStringSync(), contains('    - assets/fonts/extra/\n'));
    });
  });

  group('TapFontScope', () {
    testWidgets('換了字體：TapText 換成新的那一套，底下已經建好的元件都重建；拆掉時換回預設', (tester) async {
      final seen = <(String, String)>[];
      // 同一個元件：TapFontScope 重建時它不會因為外層給了新的元件而重建，只會因為字體換了被標成要重建。
      final reads = _Reads(seen);
      Widget app(String ui, String mono) => TapFontScope(
        ui: ui,
        mono: mono,
        chat: 'ui',
        system: false,
        builder: (_) => Directionality(textDirection: TextDirection.ltr, child: reads),
      );
      await tester.pumpWidget(app('system', 'inconsolata'));
      expect(seen.last, ('Inter', 'Inconsolata'));
      await tester.pumpWidget(app('geist', 'jetbrains'));
      expect(seen.last, ('Geist', 'JetBrainsMono'));
      expect(TapText.code.family, 'JetBrainsMono');
      final text = tester.widget<Text>(find.text('样字'));
      expect(text.style!.fontFamily, 'Geist');
      // 沒有換字體的重建不會再整棵重建。
      final count = seen.length;
      await tester.pumpWidget(app('geist', 'jetbrains'));
      expect(seen.length, count);
      await tester.pumpWidget(const SizedBox());
      expect((TapText.ui, TapText.code), (TapFaces.inter, TapFaces.inconsolata));
    });

    testWidgets('字重：中等、较粗讓介面與對話的字加粗一、兩級，粗體跟著加粗，等寬字不變；拆掉時換回標準', (tester) async {
      late (FontWeight, FontWeight, FontWeight, FontWeight) seen;
      Widget app(String weight) => TapFontScope(
        ui: 'system',
        mono: 'inconsolata',
        chat: 'ui',
        weight: weight,
        system: false,
        builder: (_) => Builder(
          builder: (context) {
            seen = (
              TapText.sans(13).fontWeight!,
              TapText.sans(13, weight: FontWeight.w600).fontWeight!,
              TapText.mono(13).fontWeight!,
              tapWeight(FontWeight.w600),
            );
            return const SizedBox();
          },
        ),
      );
      await tester.pumpWidget(app('regular'));
      expect(seen, (FontWeight.w400, FontWeight.w600, FontWeight.w400, FontWeight.w600));
      await tester.pumpWidget(app('medium'));
      expect(seen, (FontWeight.w500, FontWeight.w700, FontWeight.w400, FontWeight.w700));
      await tester.pumpWidget(app('bold'));
      expect(seen, (FontWeight.w600, FontWeight.w800, FontWeight.w400, FontWeight.w800));
      // 可變字型（Inconsolata）的 wght 也不變。
      expect(TapText.mono(13).fontVariations, [const FontVariation('wght', 400)]);
      expect(TapFace.boosted(FontWeight.w800, 2), FontWeight.w900);
      await tester.pumpWidget(const SizedBox());
      expect(TapFace.boost, 0);
    });

    testWidgets('對話字體：ChatText 照 TapFonts 給的（「跟随界面」照介面）', (tester) async {
      late TapFace face;
      Widget app(String chat) => TapFontScope(
        ui: 'plex-sans',
        mono: 'inconsolata',
        chat: chat,
        system: false,
        builder: (context) => ChatText.fromPrefs(
          context,
          child: Builder(
            builder: (context) {
              face = ChatText.faceOf(context);
              return const SizedBox();
            },
          ),
        ),
      );
      await tester.pumpWidget(app('ui'));
      expect(face.family, 'IBMPlexSans');
      await tester.pumpWidget(app('serif'));
      expect(face.family, 'NotoSerifSC');
      await tester.pumpWidget(app('fira'));
      expect((face.family, face.mono), ('FiraCode', true));
    });

    testWidgets('終端照等寬字體算格子：JetBrains Mono 12px 一格 7.2×16，手機塞得下 51×39', (tester) async {
      await phone(tester);
      final terminal = SessionTerminal(cols: 51, rows: 39)..write(bytes(demo()));
      final fits = <(int, int)>[];
      await tester.pumpWidget(
        TapFontScope(
          ui: 'system',
          mono: 'jetbrains',
          chat: 'ui',
          system: false,
          builder: (_) => wrap(
            stage(terminal: terminal, size: (cols: 51, rows: 39), onFit: (cols, rows) => fits.add((cols, rows))),
            Brightness.light,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      // (378 − 6) / 7.2 = 51.6；633.5 / 16 = 39.6。
      expect(fits, [(51, 39)]);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/terminal_jetbrains.png'));
    });
  });

  test('等寬字型的量法來自打包的字型（tool/fonts/build.py 讀出）', () {
    expect(monoMetrics['Inconsolata'], (ascent: 0.859, descent: 0.19, advance: 0.5));
    expect(monoMetrics['JetBrainsMono'], (ascent: 1.02, descent: 0.3, advance: 0.6));
    expect(monoMetrics['IBMPlexMono']!.ascent, 1.025);
  });
}
