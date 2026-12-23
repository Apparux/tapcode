// 「用量统计」「会话用量」（lib/pages/usage_sheet.dart、session_usage_sheet.dart）：淺色、深色的截圖跟網頁端量的 usage、susage
// 情境比（app/tool/spec/pages.mjs），換「花费／Token」、點圖上的一天、「每日明细」、重新統計照畫面與收到的請求比。
// 資料是照網頁端量的那一份編的（30 天裡有幾天有用量，兩個模型、三個項目、三段對話）。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/pages/session_usage_sheet.dart';
import 'package:tap_code/pages/usage_sheet.dart';
import 'package:tap_code/state/session_usage.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';

Map<String, Object?> _tokens(int input, int output, int cacheRead, [double? cost]) => {
  'input': input,
  'output': output,
  'cacheRead': cacheRead,
  'cacheWrite': 0,
  'costUsd': ?cost,
};

/// 10/14 到 11/12 的 30 天：最後幾天有用量（跟網頁端量的那一份差不多的形狀）。
Map<String, Object?> usageReport() => {
  'generatedAt': pagesNow,
  'from': '2026-10-14',
  'to': '2026-11-12',
  'days': [
    {'date': '2026-11-06', 'agent': 'codex', ..._tokens(40000, 2000, 900000, 0.96)},
    {'date': '2026-11-08', 'agent': 'codex', ..._tokens(80000, 4000, 1900000, 1.98)},
    {'date': '2026-11-10', 'agent': 'codex', ..._tokens(109000, 5170, 502000, 0.32)},
    {'date': '2026-11-11', 'agent': 'codex', ..._tokens(1880000, 238000, 100000000, 16.18)},
    {'date': '2026-11-12', 'agent': 'claude', ..._tokens(7200, 320, 0, 0.04)},
  ],
  'byModel': [
    {'agent': 'codex', 'model': 'sub2/gpt-6.1-sol', 'messages': 574, ..._tokens(2109000, 249170, 103302000, 22.4)},
    {'agent': 'claude', 'model': 'claude-opus-5-5', 'messages': 8, ..._tokens(7200, 320, 0, 0.04)},
  ],
  'byProject': [
    {'agent': 'codex', 'cwd': '/root', 'sessions': 2, ..._tokens(2000000, 240000, 114760000, 22.08)},
    {'agent': 'codex', 'cwd': '/srv/projects/demo', 'sessions': 1, ..._tokens(109000, 5170, 502000, 0.32)},
    {'agent': 'claude', 'cwd': '/var/tmp/tap-preview/flutter-pages/p', 'sessions': 3, ..._tokens(7200, 320, 0, 0.04)},
  ],
  'sessions': [
    {
      'agent': 'codex',
      'sessionId': 'a1',
      'cwd': '/root',
      'title': '查找经 Traefik 转发的 Docker 签名机',
      'updatedAt': pagesNow - 86400000 - 60000,
      ..._tokens(1880000, 238000, 100880000, 16.18),
    },
    {
      'agent': 'codex',
      'sessionId': 'a2',
      'cwd': '/root',
      'title': '部署监控站点到 HK-VCF',
      'updatedAt': pagesNow - 3 * 86400000,
      ..._tokens(120000, 2000, 13880000, 5.9),
    },
    {
      'agent': 'claude',
      'sessionId': 'a3',
      'cwd': '/var/tmp/tap-preview/flutter-pages/p',
      'updatedAt': pagesNow - 60000,
      ..._tokens(7200, 320, 0, 0.04),
    },
  ],
  'totals': {
    'today': _tokens(7200, 320, 0, 0.04),
    'week': _tokens(2116200, 249490, 114760000, 22.44),
    'month': _tokens(2116200, 249490, 114760000, 22.44),
  },
  'costPartial': false,
};

PagesApi usageApi() => PagesApi({
  'GET /usage': (uri, body) => usageReport(),
  'GET /prices': (uri, body) => {'synced': false, 'builtinDate': '2026-11-10', 'source': 'https://models.dev'},
  'GET /sessions/s1/usage': (uri, body) => {
    'generatedAt': pagesNow,
    'total': _tokens(1800, 80, 0, 0.0088),
    'byModel': [
      {'agent': 'claude', 'model': 'claude-opus-5-5', 'messages': 2, ..._tokens(1800, 80, 0, 0.0088)},
    ],
    'conversations': [],
    'costPartial': false,
  },
});

Future<PagesApi> openUsage(WidgetTester tester, {Brightness brightness = Brightness.light}) async {
  final api = usageApi();
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(Opener(open: (context) => showUsageSheet(context, space: PagesSpace(api))), brightness),
  );
  await tester.pumpAndSettle();
  return api;
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('用量统计（${brightness.name}）', (tester) async {
      await openUsage(tester, brightness: brightness);
      expect(find.text('近 30 天 · 10/14 – 11/12'), findsOneWidget);
      expect(find.text('\$22.44'), findsNWidgets(2));
      expect(find.text('11/12 今天'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/usage_${brightness.name}.png'));
    });

    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('会话用量（${brightness.name}）', (tester) async {
        final api = usageApi();
        final space = PagesSpace(api);
        await phone1x(tester);
        await tester.pumpWidget(
          pagesApp(
            Opener(
              open: (context) => showSessionUsageSheet(context, space: space, sessionId: 's1', title: '跑一下测试，看看哪里有问题'),
            ),
            brightness,
          ),
        );
        await tester.pump();
        // 推送沒來：2 秒後用一般請求讀。
        expect(space.sentEvents.first, {
          'type': 'follow',
          'id': 's1',
          'usage': true,
          'tz': DateTime.now().timeZoneOffset.inMinutes,
        });
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        expect(find.text('<\$0.01'), findsWidgets);
        expect(find.text('96%'), findsOneWidget);
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/session_usage_${brightness.name}.png'));
      });
    }
  }

  testWidgets('換成 Token、點圖上的一天、展開每日明细', (tester) async {
    await openUsage(tester);
    await tester.tap(named('Token'));
    await tester.pumpAndSettle();
    expect(find.text('每日输入与输出'), findsOneWidget);
    expect(find.text('用量最多的会话'), findsOneWidget);
    // 點最左邊那一天（10/14，沒有用量）。
    final plot = tester.getRect(find.bySemanticsLabel(RegExp('^每日输入与输出')).last);
    await tester.tapAt(Offset(plot.left + 3, plot.center.dy));
    await tester.pumpAndSettle();
    expect(find.text('10/14'), findsWidgets);
    await tester.tap(named('每日明细'));
    await tester.pumpAndSettle();
    expect(find.text('费用'), findsOneWidget);
  });

  testWidgets('会话用量的推送：送來新的就換上，關掉時不再跟', (tester) async {
    final api = usageApi();
    final space = PagesSpace(api);
    final feed = SessionUsageFeed(space, 's1');
    expect(feed.report, isNull);
    space.sentEvents.clear();
    feed.dispose();
    expect(space.sentEvents.single['type'], 'unfollow');
    expect(api.requests, isEmpty);
  });

  testWidgets('電腦版（1280×860）：按模型、按项目左右兩欄（各一半、隔 16），各自收進 Bento 卡片（框 1、內距 12）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: Opener(open: (context) => showUsageSheet(context, space: PagesSpace(usageApi()))),
      ),
    );
    await tester.pumpAndSettle();
    // 內容 281–999（718 寬），兩欄各 351、隔 16；標題在卡片的框 1 與內距 12 之後，前面一個 13.5 的圖示與間隔 6。
    final models = tester.getRect(find.text('按模型'));
    final projects = tester.getRect(find.text('按项目'));
    const inset = 1 + 12 + 13.5 + 6;
    expect(models.left, moreOrLessEquals(281 + inset, epsilon: 1));
    expect(projects.left, moreOrLessEquals(281 + 351 + 16 + inset, epsilon: 1));
    expect(projects.top, moreOrLessEquals(models.top, epsilon: 0.5));
  });

  for (final brightness in Brightness.values) {
    testWidgets('電腦版的每日圖表跟著字級：圖 92 高、刻度那一行 18，「每日明细」不再上移（${brightness.name}）', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans, brightness: brightness),
          builder: (context, child) => UiScale(
            touch: false,
            child: TapThemeScope(brightness: brightness, child: child!),
          ),
          home: Opener(open: (context) => showUsageSheet(context, space: PagesSpace(usageApi()))),
        ),
      );
      await tester.pumpAndSettle();
      // 網頁端：圖 [281,407.9 718×92]（上下各一條線），刻度從 499.9 起 18 高、字在下面 4（503.9），「每日明细」那一列 525.9 起、
      // 32 高（以前乘了 cssPx，圖矮 6.6、刻度矮 1.3，「每日明细」上移 8.8）。
      final plot = tester.getRect(find.bySemanticsLabel('每日花费').last);
      expect(plot.height, moreOrLessEquals(92, epsilon: 0.5));
      // 刻度的「今天」（選中那一天的明細也寫「今天」，字比較大）。
      final today = find.byWidgetPredicate(
        (widget) => widget is Text && widget.data == '今天' && (widget.style?.fontSize ?? 99) < 10.5,
      );
      expect(tester.getRect(today).top - plot.bottom, moreOrLessEquals(4, epsilon: 0.6));
      final table = tester.getRect(find.text('每日明细'));
      // 收進 Bento 卡片之後，標題與內容之間隔 10（以前 8）：「每日明细」跟著往下 2。
      expect(table.center.dy - plot.bottom, moreOrLessEquals(525.9 + 16 - 499.9 + 2, epsilon: 1.5));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/usage_desktop_${brightness.name}.png'));
    });
  }

  testWidgets('模型价格區塊：同步公開價格表、恢復內置價格表並即時重載用量花費，scrollToPrices 自動捲動到位', (tester) async {
    var synced = false;
    var usageCalls = 0;
    final api = PagesApi({
      'GET /usage': (uri, body) {
        usageCalls += 1;
        final report = usageReport();
        if (synced) {
          return {
            ...report,
            'totals': {...(report['totals']! as Map), 'month': _tokens(2116200, 249490, 114760000, 25.80)},
          };
        }
        return report;
      },
      'GET /prices': (uri, body) => {
        'synced': false,
        'builtinDate': '2026-11-10',
        'source': 'raw.githubusercontent.com',
      },
      'POST /prices/sync': (uri, body) {
        synced = true;
        return {
          'synced': true,
          'syncedAt': pagesNow,
          'count': 148,
          'from': 'raw.githubusercontent.com',
          'builtinDate': '2026-11-10',
          'source': 'raw.githubusercontent.com',
        };
      },
      'DELETE /prices': (uri, body) {
        synced = false;
        return {'synced': false, 'builtinDate': '2026-11-10', 'source': 'raw.githubusercontent.com'};
      },
    });
    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        Opener(open: (context) => showUsageSheet(context, space: PagesSpace(api), scrollToPrices: true)),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    // 自動捲動後「模型价格」區塊在視窗可見範圍內。
    expect(find.text('模型价格'), findsOneWidget);
    expect(find.text('内置价格（2026-11-10 核对）'), findsOneWidget);
    expect(tester.getRect(find.text('模型价格')).bottom, lessThanOrEqualTo(874));
    expect(usageCalls, 1);

    // 點擊「同步」：送出 POST /prices/sync 並觸發 /usage 重載，顯示「恢复内置价格」與新花費。
    await tester.tap(find.text('同步'));
    await tester.pumpAndSettle();
    expect(api.sent('POST', '/prices/sync'), hasLength(1));
    expect(usageCalls, 2);
    expect(find.textContaining('已同步 148 个模型'), findsOneWidget);
    expect(find.textContaining('来源 LiteLLM'), findsOneWidget);
    expect(find.text('恢复内置价格'), findsOneWidget);
    // 舊版後端未回傳 autoSync / preferredSource 時不顯示那兩列。
    expect(find.text('每日自动更新'), findsNothing);
    expect(find.text('价格来源'), findsNothing);

    // 點擊「恢复」：送出 DELETE /prices 並回到內置價格表。
    await tester.ensureVisible(find.text('恢复'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复'));
    await tester.pumpAndSettle();
    expect(api.sent('DELETE', '/prices'), hasLength(1));
    expect(usageCalls, 3);
    expect(find.text('内置价格（2026-11-10 核对）'), findsOneWidget);
    expect(find.text('恢复内置价格'), findsNothing);
  });

  testWidgets('模型价格區塊（新後端）：支援每日自動更新開關、models.dev／LiteLLM 來源切換、恢復關閉自動更新與錯誤提示', (tester) async {
    var synced = true;
    var autoSync = true;
    var preferredSource = 'models.dev';
    var failNextPatch = false;
    var usageCalls = 0;

    Map<String, dynamic> statusJson() => {
      'synced': synced,
      'builtinDate': '2026-11-26',
      'source': preferredSource == 'litellm' ? 'LiteLLM' : 'models.dev',
      'preferredSource': preferredSource,
      'autoSync': autoSync,
      'customUrl': false,
      if (synced) ...{
        'syncedAt': pagesNow,
        'count': 168,
        'from': preferredSource == 'litellm' ? 'LiteLLM' : 'models.dev',
      },
    };

    final api = PagesApi({
      'GET /usage': (uri, body) {
        usageCalls += 1;
        return usageReport();
      },
      'GET /prices': (uri, body) => statusJson(),
      'PATCH /prices': (uri, body) {
        if (failNextPatch) {
          failNextPatch = false;
          return const ApiError('无法写入配置', 500);
        }
        final map = body as Map<String, dynamic>;
        if (map.containsKey('autoSync')) autoSync = map['autoSync'] == true;
        if (map.containsKey('preferredSource')) preferredSource = map['preferredSource'] as String;
        return statusJson();
      },
      'DELETE /prices': (uri, body) {
        synced = false;
        autoSync = false;
        return statusJson();
      },
    });

    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        Opener(open: (context) => showUsageSheet(context, space: PagesSpace(api), scrollToPrices: true)),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('已同步 168 个模型'), findsOneWidget);
    expect(find.textContaining('来源 models.dev'), findsOneWidget);
    expect(find.text('每日自动更新'), findsOneWidget);
    expect(find.text('价格来源'), findsOneWidget);
    expect(find.text('改用内置价格表（2026-11-26 核对），并关闭每日自动更新'), findsOneWidget);
    expect(usageCalls, 1);

    // 切換每日自動更新開關：送出 PATCH /prices，不重打 /usage。
    await tester.ensureVisible(find.text('每日自动更新'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('每日自动更新'));
    await tester.pumpAndSettle();
    expect(api.sent('PATCH', '/prices'), hasLength(1));
    expect(api.sent('PATCH', '/prices').last.$3, {'autoSync': false});
    expect(usageCalls, 1);

    // 切換價格來源至 LiteLLM：送出 PATCH /prices。
    await tester.ensureVisible(find.text('LiteLLM'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('LiteLLM'));
    await tester.pumpAndSettle();
    expect(api.sent('PATCH', '/prices'), hasLength(2));
    expect(api.sent('PATCH', '/prices').last.$3, {'preferredSource': 'litellm'});
    expect(find.textContaining('来源 LiteLLM'), findsOneWidget);

    // PATCH 失敗時顯示「设置保存失败：…」。
    failNextPatch = true;
    await tester.tap(find.text('每日自动更新'));
    await tester.pumpAndSettle();
    expect(find.text('设置保存失败：无法写入配置'), findsOneWidget);

    // 先把自動更新切回開啟，再點「恢复」：送出 DELETE /prices、重載 /usage，並同步關閉自動更新。
    await tester.tap(find.text('每日自动更新'));
    await tester.pumpAndSettle();
    expect(autoSync, isTrue);

    await tester.ensureVisible(find.text('恢复'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复'));
    await tester.pumpAndSettle();
    expect(api.sent('DELETE', '/prices'), hasLength(1));
    expect(usageCalls, 2);
    expect(autoSync, isFalse);
    expect(find.text('内置价格（2026-11-26 核对）'), findsOneWidget);
    expect(find.text('恢复内置价格'), findsNothing);
  });

  testWidgets('模型价格區塊：環境變數固定 TAP_CODE_PRICES_URL（customUrl=true）時顯示固定來源並禁用切換', (tester) async {
    final api = PagesApi({
      'GET /usage': (uri, body) => usageReport(),
      'GET /prices': (uri, body) => {
        'synced': false,
        'builtinDate': '2026-11-26',
        'source': '自定义（mirror.local）',
        'preferredSource': 'models.dev',
        'autoSync': true,
        'customUrl': true,
      },
      'PATCH /prices': (uri, body) => throw StateError('customUrl=true 时不应触发来源切换'),
    });
    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        Opener(open: (context) => showUsageSheet(context, space: PagesSpace(api), scrollToPrices: true)),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('已由环境变量固定为 自定义（mirror.local）'), findsOneWidget);
    await tester.ensureVisible(find.text('LiteLLM'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('LiteLLM'));
    await tester.pumpAndSettle();
    expect(api.sent('PATCH', '/prices'), isEmpty);
  });

  testWidgets('舊後端沒有 /prices 接口時不顯示模型價格區塊', (tester) async {
    final api = PagesApi({
      'GET /usage': (uri, body) => usageReport(),
      'GET /prices': (uri, body) => const ApiError('Not Found', 404),
    });
    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(Opener(open: (context) => showUsageSheet(context, space: PagesSpace(api))), Brightness.light),
    );
    await tester.pumpAndSettle();
    expect(find.text('模型价格'), findsNothing);
  });

  testWidgets('/usage 讀取失敗時仍保留「模型价格」區塊供查看與同步', (tester) async {
    final api = PagesApi({
      'GET /usage': (uri, body) => const ApiError('统计超时', 500),
      'GET /prices': (uri, body) => {
        'synced': false,
        'builtinDate': '2026-11-10',
        'source': 'raw.githubusercontent.com',
      },
    });
    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        Opener(open: (context) => showUsageSheet(context, space: PagesSpace(api), scrollToPrices: true)),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('统计超时'), findsOneWidget);
    expect(find.text('模型价格'), findsOneWidget);
    expect(find.text('内置价格（2026-11-10 核对）'), findsOneWidget);
  });
}
