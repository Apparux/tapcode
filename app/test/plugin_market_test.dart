// 設定 →「插件」（lib/pages/settings/plugin_market.dart）與語言轉換的設定頁（lib/plugins/lang_convert/settings_page.dart）：
// 截圖跟網頁端量的 settings 情境比（`SECTION=插件`、`SECTION=插件 CLICK=语言转换`，手機淺色與深色）；開關、安裝與卸載、
// 設定頁的草稿與保存照假的後端收到的請求比。
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/plugins/lang_convert/settings_page.dart' show LangConvertSettings;

import 'golden_tones.dart';
import 'plugins_fixture.dart';
import 'settings_test.dart' show FakeApi, open, tapText;

/// 假的後端裡插件的狀態：開關、卸載照請求改，回整份清單；語言轉換的設定照 PUT 存著。
class _Plugins {
  final enabled = <String, bool>{};
  final removed = <String>{};
  Map<String, Object?>? settings;

  Map<String, Object?> list() {
    final json = defaultPluginList(enabled: enabled);
    for (final entry in json['plugins']! as List) {
      final item = entry as Map<String, Object?>;
      if (removed.contains((item['manifest']! as Map)['id'])) item['installed'] = false;
    }
    return json;
  }

  Object? answer(String method, String path, Object? body) {
    if (path == '/plugins/lang-convert/settings') {
      if (method == 'PUT') {
        settings = ((body! as Map)['settings'] as Map).cast<String, Object?>();
        return {'ok': true};
      }
      return {'settings': settings};
    }
    final id = path.startsWith('/plugins/') ? path.substring('/plugins/'.length).split('/').first : null;
    if (method == 'PATCH' && id != null) {
      enabled[id] = (body! as Map)['enabled'] as bool;
      return list();
    }
    if (method == 'DELETE' && id != null) {
      removed.add(id);
      return list();
    }
    if (method == 'POST' && id != null && path.endsWith('/install')) {
      removed.remove(id);
      return list();
    }
    if (method == 'GET' && path == '/plugins') return list();
    return null;
  }
}

/// 收到過這個請求（body 是 Map 時比內容）。
bool _sent(FakeApi api, String method, String path, [Map<String, Object?>? body]) => api.requests.any(
  (request) =>
      request.$1 == method &&
      request.$2 == path &&
      (body == null || body.entries.every((entry) => (request.$3 as Map?)?[entry.key] == entry.value)),
);

Future<({FakeApi api, _Plugins plugins})> _openPlugins(
  WidgetTester tester, {
  Brightness brightness = Brightness.light,
  _Plugins? state,
}) async {
  final plugins = state ?? _Plugins();
  final opened = await open(tester, brightness: brightness, extra: plugins.answer);
  await tapText(tester, '插件');
  return (api: opened.workspace.api, plugins: plugins);
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('插件市場：每列是圖示、名稱與版本、狀態 · 簡介，右邊是開關（${brightness.name}）', (tester) async {
      await _openPlugins(tester, brightness: brightness);
      expect(find.text('插件市场'), findsOneWidget);
      expect(find.text('已启用 · 回复里的代码块照语言上色，颜色跟着主题'), findsOneWidget);
      expect(find.bySemanticsLabel('停用代码高亮'), findsOneWidget);
      expect(find.textContaining('插件放在执行主机的 plugins 文件夹'), findsOneWidget);
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/plugins_${brightness.name}.png'));
    });

    testWidgets('语言转换的插件頁：說明、停用與卸載、插件文件夾，底下是它的設定（${brightness.name}）', (tester) async {
      await _openPlugins(tester, brightness: brightness);
      await tapText(tester, '语言转换');
      expect(find.bySemanticsLabel('返回插件'), findsOneWidget);
      expect(find.text('Tap-Code'), findsOneWidget);
      // 說明列的最後一項是設定頁摘要的第一項。
      expect(find.text('简体 → 繁体'), findsOneWidget);
      expect(find.text('转换语言'), findsOneWidget);
      expect(find.text('发送前自动转为繁体'), findsOneWidget);
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/plugin_zhtw_${brightness.name}.png'));
    });
  }

  // 手機標題列的返回寫「插件」；電腦右邊那一欄上面是路徑「‹ 插件 · 代码高亮」，點「插件」回到清單。
  testWidgets('電腦：插件頁上面的路徑寫「插件 · 代码高亮」，點「插件」回到清單', (tester) async {
    final plugins = _Plugins();
    await open(tester, desktop: true, extra: plugins.answer);
    await tapText(tester, '插件');
    await tapText(tester, '代码高亮');
    expect(find.bySemanticsLabel('返回插件'), findsOneWidget);
    expect(find.text('停用'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('返回插件'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('停用代码高亮'), findsOneWidget);
  });

  testWidgets('清單的開關：按了就送上伺服器，換上回傳的清單', (tester) async {
    final opened = await _openPlugins(tester);
    await tester.tap(find.bySemanticsLabel('停用代码高亮'));
    await tester.pumpAndSettle();
    expect(_sent(opened.api, 'PATCH', '/plugins/code-highlight', {'enabled': false}), isTrue);
    expect(find.text('已停用 · 回复里的代码块照语言上色，颜色跟着主题'), findsOneWidget);
    expect(find.bySemanticsLabel('启用代码高亮'), findsOneWidget);
  });

  testWidgets('插件頁：停用、卸載要再確認（0.6 秒後才按得下），卸載後是「安装」', (tester) async {
    final opened = await _openPlugins(tester);
    await tapText(tester, '图表与公式');
    await tapText(tester, '停用');
    expect(_sent(opened.api, 'PATCH', '/plugins/diagrams', {'enabled': false}), isTrue);
    expect(find.text('启用'), findsOneWidget);
    await tapText(tester, '卸载');
    expect(find.text('卸载后插件文件夹与设置都会保留，重新安装时还原'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.bySemanticsLabel('卸载'));
    await tester.pumpAndSettle();
    expect(_sent(opened.api, 'DELETE', '/plugins/diagrams'), isTrue);
    expect(find.text('安装'), findsWidgets);
    await tapText(tester, '安装');
    expect(_sent(opened.api, 'POST', '/plugins/diagrams/install'), isTrue);
    expect(find.text('卸载'), findsOneWidget);
  });

  testWidgets('停用的语言转换：沒有設定頁，寫「插件已停用」', (tester) async {
    final state = _Plugins()..enabled['lang-convert'] = false;
    await _openPlugins(tester, state: state);
    await tapText(tester, '语言转换');
    expect(find.text('插件已停用：启用后才能在这里改它的设置'), findsOneWidget);
    expect(find.text('转换语言'), findsNothing);
  });

  testWidgets('语言转换的設定：改了就存（只換改過的幾項，點選紀錄照舊留著），存好可撤銷', (tester) async {
    final state = _Plugins()..settings = {'picks': '{"软件":{"軟件":2}}', 'personal': '[["软件","軟體"]]'};
    final opened = await _openPlugins(tester, state: state);
    await tapText(tester, '语言转换');
    expect(
      find.descendant(of: find.byType(LangConvertSettings), matching: find.textContaining('软件', findRichText: true)),
      findsOneWidget,
    );
    expect(find.text('更改自动保存'), findsWidgets);
    expect(find.text('保存'), findsNothing);
    List<(String, String, Object?)> puts() => [
      for (final request in opened.api.requests)
        if (request.$1 == 'PUT' && request.$2 == '/plugins/lang-convert/settings') request,
    ];
    Map<String, Object?> sent() => ((puts().last.$3! as Map)['settings'] as Map).cast<String, Object?>();
    // 切開關：馬上存。
    await tester.tap(find.bySemanticsLabel('Claude Code'));
    await tester.pumpAndSettle();
    expect(puts(), hasLength(1));
    expect(sent()['convertOnSend'], '{"claude":true,"codex":false}');
    // 設定頁沒有的點選紀錄照舊留著。
    expect(sent()['picks'], '{"软件":{"軟件":2}}');
    expect(find.text('已保存'), findsWidgets);
    // 個人詞庫：加一個詞、刪掉原本的詞，各存一次。
    Finder field(String placeholder) =>
        find.byWidgetPredicate((widget) => widget is CupertinoTextField && widget.placeholder == placeholder);
    await tester.ensureVisible(field('原文（简体）'));
    await tester.pumpAndSettle();
    await tester.tap(field('原文（简体）'));
    await tester.enterText(field('原文（简体）'), '视频');
    await tester.tap(field('写成'));
    await tester.enterText(field('写成'), '影片');
    await tester.pump();
    await tester.tap(find.text('加入'));
    await tester.pumpAndSettle();
    expect(find.textContaining('视频', findRichText: true), findsOneWidget);
    expect(puts(), hasLength(2));
    await tester.tap(find.bySemanticsLabel('删除“软件”'));
    await tester.pumpAndSettle();
    expect(puts(), hasLength(3));
    expect(jsonDecode(sent()['personal'] as String), [
      ['视频', '影片'],
    ]);
    expect(sent()['convertOnSend'], '{"claude":true,"codex":false}');
    expect(sent()['picks'], '{"软件":{"軟件":2}}');
    // 撤銷：換回刪掉之前的那一份。
    await tester.tap(find.text('撤销').first);
    await tester.pumpAndSettle();
    expect(puts(), hasLength(4));
    expect(jsonDecode(sent()['personal'] as String), [
      ['软件', '軟體'],
      ['视频', '影片'],
    ]);
    expect(
      find.descendant(of: find.byType(LangConvertSettings), matching: find.textContaining('软件', findRichText: true)),
      findsOneWidget,
    );
    // 「已保存」那一行的 6 秒計時走完（判斷照真的時間，換回平常那一行在 save_status_test 測）。
    await tester.pump(const Duration(seconds: 7));
  });

  testWidgets('语言转换的設定存不進去：寫原因，「重试」照同一份再存一次', (tester) async {
    final state = _Plugins();
    var fail = true;
    final opened = await open(
      tester,
      extra: (method, path, body) {
        if (method == 'PUT' && path == '/plugins/lang-convert/settings' && fail) {
          throw const ApiError('网络中断', 502);
        }
        return state.answer(method, path, body);
      },
    );
    await tapText(tester, '插件');
    await tapText(tester, '语言转换');
    await tester.tap(find.bySemanticsLabel('Claude Code'));
    await tester.pumpAndSettle();
    expect(find.textContaining('保存失败：'), findsWidgets);
    fail = false;
    await tester.tap(find.text('重试').first);
    await tester.pumpAndSettle();
    final put = opened.workspace.api.requests.lastWhere((request) => request.$1 == 'PUT');
    expect(((put.$3! as Map)['settings'] as Map)['convertOnSend'], '{"claude":true,"codex":false}');
    expect(find.text('已保存'), findsWidgets);
    await tester.pump(const Duration(seconds: 7));
  });

  testWidgets('對調來源與目標：寫法、個人詞庫只在簡體轉臺灣用語', (tester) async {
    await _openPlugins(tester);
    await tapText(tester, '语言转换');
    await tester.tap(find.bySemanticsLabel('对调源语言与目标语言'));
    await tester.pumpAndSettle();
    expect(find.text('发送前自动转为简体'), findsOneWidget);
    expect(find.text('写法选择与个人词库只用于“简体中文 → 繁体中文（台湾用语）”'), findsOneWidget);
    expect(find.text('个人词库'), findsNothing);
    expect(find.text('预览'), findsOneWidget);
  });

  testWidgets('全新安裝清單帶 defaultEnabled: false 時預設停用，啟用後同步預覽預設關閉，開啟保存寫入 preview: 1', (tester) async {
    final state = _Plugins()
      ..enabled['lang-convert'] = false
      ..settings = {'preview': '0'};
    Map<String, Object?> freshList() {
      final json = state.list();
      for (final item in json['plugins']! as List) {
        final map = item as Map<String, Object?>;
        final manifest = Map<String, Object?>.from(map['manifest']! as Map);
        if (manifest['id'] == 'lang-convert') {
          manifest['defaultEnabled'] = false;
          map['manifest'] = manifest;
        }
      }
      return json;
    }

    final opened = await open(
      tester,
      extra: (method, path, body) {
        if (method == 'GET' && path == '/plugins') return freshList();
        if (method == 'PATCH' && path == '/plugins/lang-convert') {
          state.enabled['lang-convert'] = (body! as Map)['enabled'] as bool;
          return freshList();
        }
        return state.answer(method, path, body);
      },
    );
    await tapText(tester, '插件');
    expect(find.bySemanticsLabel('启用语言转换'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('启用语言转换'));
    await tester.pumpAndSettle();
    await tapText(tester, '语言转换');
    await tester.ensureVisible(find.text('同步预览'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('同步预览'));
    await tester.pumpAndSettle();
    // 切了就存。
    final put = opened.workspace.api.requests.lastWhere((request) => request.$1 == 'PUT');
    expect(put.$2, '/plugins/lang-convert/settings');
    expect(((put.$3! as Map)['settings'] as Map)['preview'], '1');
    // 「已保存」那一行的 6 秒計時走完。
    await tester.pump(const Duration(seconds: 7));
  });

  testWidgets('从未保存过同步预览时，设置页改其他项即保存并写入明确的 preview: 0', (tester) async {
    final state = _Plugins();
    final opened = await open(tester, extra: state.answer);
    // 伺服器尚無語言轉換設定（settings 為 null）時，同步預覽預設關閉；修改其他項目即保存並明確補寫 preview: '0'。
    await tapText(tester, '插件');
    await tapText(tester, '语言转换');
    await tester.ensureVisible(find.text('正式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('正式'));
    await tester.pumpAndSettle();
    final put = opened.workspace.api.requests.lastWhere((request) => request.$1 == 'PUT');
    expect(((put.$3! as Map)['settings'] as Map), {'style': 'formal', 'preview': '0'});
    await tester.pump(const Duration(seconds: 7));
  });
}
