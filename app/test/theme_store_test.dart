// 設定的「主题商店」（pages/settings/theme_store.dart，web/src/ThemeStore.tsx）：清單的每一列（預覽、名稱與說明，右邊安裝、
// 啟用或「无法使用」）、主題頁（大預覽、作者與標籤、說明、出處，安裝、卸載前的確認）。清單是測試後端讀到的那一份
// （test/fixtures/themes.json：官方的 7 個與自己做的 1 個，設計變數只留預覽與終端配色要的），跟網頁端量的同一份
// （app/tool/spec/measure.mjs 的 settings 加 `SECTION=主题商店`，`CLICK=Claude` 打開主題頁）。安裝、卸載、啟用照假的後端
// 收到的請求比；裝好、能用的那一列有「使用」，主題頁有「使用这个主题」（選用、深淺與終端配色見 test/theme_pack_test.dart）。
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/themes.dart';
import 'package:tap_code/pages/settings/appearance_page.dart' show AppearancePage;
import 'package:tap_code/pages/settings/parts.dart' show SettingsSeg;
import 'package:tap_code/pages/settings/theme_store.dart'
    show ClaudeThemePage, OfficialThemePage, ThemePage, ThemeStorePage;
import 'package:tap_code/ui/theme_swatch.dart';

import 'settings_test.dart' show open, tapText;

/// 假的後端裡的主題清單：安裝、卸載、啟用照請求改，傳回整份。
class _Themes {
  _Themes() : list = jsonDecode(File('test/fixtures/themes.json').readAsStringSync()) as Map<String, dynamic>;

  final Map<String, dynamic> list;
  final sent = <(String, String)>[];

  /// 送來的內容（跟 [sent] 同一個順序）。
  final bodies = <Object?>[];

  Map<String, dynamic> theme(String id) =>
      (list['themes'] as List).cast<Map<String, dynamic>>().firstWhere((item) => item['id'] == id);

  Object? answer(String method, String path, Object? body) {
    if (!path.startsWith('/themes')) return null;
    if (method != 'GET') {
      sent.add((method, path));
      bodies.add(body);
    }
    final id = path.split('/').length > 2 ? Uri.decodeComponent(path.split('/')[2]) : null;
    switch ((method, path)) {
      case ('GET', '/themes'):
        break;
      case ('POST', _) when path.endsWith('/install'):
        theme(id!)['installed'] = true;
        theme(id)['enabled'] = true;
      case ('DELETE', _):
        theme(id!)['installed'] = false;
      case ('PATCH', _):
        theme(id!)['enabled'] = (body! as Map)['enabled'];
      default:
        return null;
    }
    return jsonDecode(jsonEncode(list));
  }
}

/// 打開設定 →「外观」→「主题商店」。
Future<_Themes> _store(WidgetTester tester, {Brightness brightness = Brightness.light, _Themes? themes}) async {
  final fake = themes ?? _Themes();
  await open(tester, brightness: brightness, extra: fake.answer);
  await tapText(tester, '外观');
  await tapText(tester, '主题商店');
  return fake;
}

Finder _named(String label) => find.bySemanticsLabel(label);

Finder _inStore(Finder finder) => find.descendant(of: find.byType(ThemeStorePage), matching: finder);

void main() {
  test('測試用的清單讀得出來：8 個主題，液态玻璃的預覽是漸層', () {
    final list = ThemeList.fromJson(_Themes().list);
    expect(list.themes, hasLength(8));
    final glass = list.themes.firstWhere((item) => item.id == 'liquid-glass');
    expect(previewOf(glass).bg, contains('radial-gradient'));
  });

  testWidgets('清單：內建 Claude 與经典標示「内置」並可原地切換；沒裝的商店主題按「安装」裝好後提供原地「使用」', (tester) async {
    final themes = await _store(tester);
    expect(find.text('官方内置'), findsOneWidget);
    expect(find.text('官方默认'), findsOneWidget);
    expect(find.text('官方备选'), findsOneWidget);
    expect(find.text('内置'), findsNWidgets(2));
    expect(find.text('当前使用'), findsOneWidget);
    expect(_named('使用经典'), findsOneWidget);
    expect(find.text('主题安装在服务器上，所有设备共用；安装后可直接点击「使用」在当前设备即时生效'), findsOneWidget);
    final harness = themes.theme('harness')['manifest'] as Map;
    expect(find.text('未安装 · ${harness['summary']}'), findsOneWidget);
    final install = _named('安装Harness');
    expect(install, findsOneWidget);
    await tester.ensureVisible(install);
    await tester.pumpAndSettle();
    await tester.tap(install);
    await tester.pumpAndSettle();
    expect(themes.sent, [('POST', '/themes/harness/install')]);
    expect(find.text('已安装 · ${harness['summary']}'), findsOneWidget);
    expect(_named('安装Harness'), findsNothing);
    expect(_named('使用Harness'), findsOneWidget);
    // 自訂主題放入目錄說明。
    expect(find.textContaining('自定义主题放入'), findsOneWidget);
  });

  testWidgets('主題頁：作者與標籤、說明、出處；安裝後提供「前往外观选用」，「卸载」先就地確認 0.6 秒後才按得下', (tester) async {
    final themes = await _store(tester);
    final row = _inStore(_named('Harness'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    // 推入的主題頁底下還有商店那一頁（也有「安装」）：只在主題頁裡找。
    Finder page(Finder finder) => find.descendant(of: find.byType(ThemePage), matching: finder);
    final manifest = themes.theme('harness')['manifest'] as Map;
    expect(page(find.text(manifest['author'] as String)), findsOneWidget);
    expect(page(find.text(manifest['description'] as String)), findsOneWidget);
    // 商店詳情頁不含改本機草稿的「使用这个主题」「深浅」「终端配色」切換器。
    expect(page(find.text('使用这个主题')), findsNothing);
    expect(page(find.byType(SettingsSeg<String>)), findsNothing);
    expect(page(find.text('前往外观选用')), findsNothing);
    await tester.ensureVisible(page(find.text('安装')));
    await tester.pumpAndSettle();
    await tester.tap(page(find.text('安装')));
    await tester.pumpAndSettle();
    expect(themes.sent.last, ('POST', '/themes/harness/install'));
    // 裝好後提供前往本設備「外观」選用的入口。
    expect(page(find.text('前往外观选用')), findsOneWidget);
    await tester.tap(page(find.text('卸载')));
    await tester.pump();
    expect(page(find.text('卸载后选用该主题的设备将恢复默认主题；重新安装后可再次选用')), findsOneWidget);
    expect(find.bySemanticsLabel('取消'), findsOneWidget);
    // 剛出現的確認鍵按不下。
    await tester.tap(page(find.text('卸载')));
    await tester.pump();
    expect(themes.sent, hasLength(1));
    await tester.pump(const Duration(milliseconds: 700));
    await tester.ensureVisible(page(find.text('卸载')));
    await tester.pump();
    await tester.tap(page(find.text('卸载')));
    await tester.pumpAndSettle();
    expect(themes.sent.last, ('DELETE', '/themes/harness'));
    expect(page(find.text('安装')), findsOneWidget);
    expect(page(find.textContaining('卸载后选用该主题的设备')), findsNothing);
  });

  testWidgets('停用的主題寫「已停用」，按「启用」送 enabled；有問題的寫原因與「无法使用」', (tester) async {
    final themes = _Themes();
    themes.theme('harness')
      ..['installed'] = true
      ..['enabled'] = false;
    themes.theme('stripe-style')['problems'] = ['不认得的文件：run.sh'];
    await _store(tester, themes: themes);
    final enable = find.text('启用');
    await tester.ensureVisible(enable);
    await tester.pumpAndSettle();
    await tester.tap(enable);
    await tester.pumpAndSettle();
    expect(themes.sent, [('PATCH', '/themes/harness')]);
    expect(themes.bodies.single, {'enabled': true});
    await tester.ensureVisible(find.text('无法使用'));
    await tester.pumpAndSettle();
    expect(find.text('无法使用'), findsOneWidget);
    expect(find.text('不认得的文件：run.sh'), findsOneWidget);
  });

  for (final brightness in Brightness.values) {
    testWidgets('截圖：主題商店（${brightness.name}）', (tester) async {
      await _store(tester, brightness: brightness);
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/theme_store_${brightness.name}.png'));
    });
  }

  group('內建官方主題頁：Claude（預設）與经典（備選）', () {
    Finder page(Finder finder) => find.descendant(of: find.byType(OfficialThemePage), matching: finder);
    Finder claudePage(Finder finder) => find.descendant(of: find.byType(ClaudeThemePage), matching: finder);

    testWidgets('點「Claude」打開內建主題詳情頁：說明選用歸本設備，點「前往外观选用」跳至本設備「外观」', (tester) async {
      await _store(tester);
      await tester.tap(_inStore(_named('Claude')));
      await tester.pumpAndSettle();
      expect(claudePage(find.text('官方默认')), findsOneWidget);
      expect(claudePage(find.textContaining('本设备 → 外观')), findsOneWidget);
      expect(claudePage(find.text('前往外观选用')), findsOneWidget);
      expect(tester.widget<ThemeSwatch>(claudePage(find.byType(ThemeSwatch))).split, isNotNull);
      await tester.tap(claudePage(find.text('前往外观选用')));
      await tester.pumpAndSettle();
      final appearance = find.byType(AppearancePage).last;
      expect(find.descendant(of: appearance, matching: find.bySemanticsLabel('Claude')).hitTestable(), findsOneWidget);
      expect(find.descendant(of: appearance, matching: find.bySemanticsLabel('放大界面')), findsOneWidget);
      expect(find.descendant(of: appearance, matching: find.text('终端保持原生深色窗口')), findsOneWidget);
    });

    for (final brightness in Brightness.values) {
      testWidgets('手機：「经典」備選主題頁（${brightness.name}）', (tester) async {
        await _store(tester, brightness: brightness);
        await tester.tap(_inStore(_named('经典')));
        await tester.pumpAndSettle();
        expect(page(find.text('经典')), findsOneWidget);
        expect(page(find.text('官方备选')), findsOneWidget);
        expect(page(find.text('前往外观选用')), findsOneWidget);
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/theme_default_phone_${brightness.name}.png'),
        );
      });

      testWidgets('電腦：「Claude」預設主題頁（${brightness.name}）', (tester) async {
        await open(tester, desktop: true, brightness: brightness, extra: _Themes().answer);
        await tapText(tester, '主题商店');
        await tester.tap(_inStore(_named('Claude')));
        await tester.pumpAndSettle();
        expect(find.bySemanticsLabel('返回主题商店'), findsOneWidget);
        expect(claudePage(find.text('Claude')), findsOneWidget);
        expect(claudePage(find.text('前往外观选用')), findsOneWidget);
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/theme_default_desktop_${brightness.name}.png'),
        );
      });
    }
  });

  testWidgets('截圖：內建 Claude 主題頁（手機 light）', (tester) async {
    await _store(tester);
    await tester.tap(_inStore(_named('Claude')));
    await tester.pumpAndSettle();
    Finder page(Finder finder) => find.descendant(of: find.byType(ClaudeThemePage), matching: finder);
    expect(page(find.text('前往外观选用')), findsOneWidget);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/theme_page_light.png'));
  });
}
