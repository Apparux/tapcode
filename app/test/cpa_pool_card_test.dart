import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/pages/session/cpa_pool_card.dart';
import 'package:tap_code/state/cpa_quota.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

Future<void> _saveShot(WidgetTester tester, String name) async {
  final dir = Platform.environment['CPA_SNAPSHOT_DIR'];
  if (dir == null || dir.isEmpty) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byType(RepaintBoundary).first);
  final image = await tester.runAsync(() => boundary.toImage(pixelRatio: 2));
  final bytes = await tester.runAsync(() => image!.toByteData(format: ui.ImageByteFormat.png));
  image!.dispose();
  await tester.runAsync(() async {
    await Directory(dir).create(recursive: true);
    await File('$dir/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
  });
}

class _FakeApi extends Api {
  _FakeApi(this.payload, {this.resetsPayload, this.usePayload}) : super('http://127.0.0.1:0', 'tok');

  Map<String, dynamic> payload;
  Map<String, dynamic>? resetsPayload;
  Map<String, dynamic>? usePayload;
  var calls = 0;
  final getPaths = <String>[];
  bool failQuota = false;
  final postCalls = <(String, Object?)>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    calls++;
    getPaths.add(path);
    if (failQuota) throw StateError('测试请求失败');
    if (path.contains('/cpa/resets') && resetsPayload != null) {
      return resetsPayload as T;
    }
    return payload as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    postCalls.add((path, body));
    return (usePayload ?? const {'outcome': 'reset'}) as T;
  }
}

Widget _wrap(Widget child, {bool dark = false, double width = 340}) => RepaintBoundary(
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: UiScale(
      touch: false,
      child: TapTheme(
        colors: dark ? TapColors.dark : TapColors.light,
        shadows: dark ? TapShadows.dark : TapShadows.light,
        dark: dark,
        child: Container(
          color: (dark ? TapColors.dark : TapColors.light).bg,
          padding: const EdgeInsets.all(16),
          width: width,
          child: child,
        ),
      ),
    ),
  ),
);

void main() {
  test('CPA 初次查询失败后，重复订阅不重试；手动刷新可恢复', () async {
    final api = _FakeApi({'configured': false})..failQuota = true;
    final store = CpaQuotaStore(api: api, agent: 'codex');
    addTearDown(store.dispose);
    await store.load(force: true);
    expect(store.error, isNotNull);
    for (var i = 0; i < 3; i++) {
      await store.load(force: true);
    }
    expect(api.calls, 1);
    api.failQuota = false;
    await store.load(refresh: true, force: true);
    expect(store.error, isNull);
    expect(api.calls, 2);
  });
  setUp(() => cpaPrivacyMasked.value = false);

  testWidgets('CpaPoolCard 展示 5h/本周額度、刷新時間、隱私馬賽克切換、展開折疊與手動刷新', (tester) async {
    const nowSecs = 1_800_000_000;
    const nowMs = nowSecs * 1000;
    final api = _FakeApi({
      'configured': true,
      'enabled': true,
      'provider': 'codex',
      'fetchedAt': nowMs,
      'summary': {
        'total': 4,
        'available': 3,
        'warning': 1,
        'exhausted': 1,
        'disabled': 0,
        'minRemainingPercent': 0.0,
        'avgRemainingPercent': 52.0,
        'nextResetAt': nowSecs + 4500,
      },
      'accounts': [
        for (var i = 1; i <= 4; i++)
          {
            'authIndex': '$i',
            'label': 'pool-$i@example.com',
            'provider': 'codex',
            'planType': 'team',
            'status': i == 4 ? 'exhausted' : 'ok',
            'disabled': false,
            'unavailable': false,
            'risk': i == 4 ? 'critical' : (i == 3 ? 'warning' : 'normal'),
            'windows': [
              {
                'id': 'code-5h',
                'label': '5 小时',
                'remainingPercent': i == 4 ? 0.0 : (i == 3 ? 15.0 : 85.0),
                'usedPercent': i == 4 ? 100.0 : (i == 3 ? 85.0 : 15.0),
                'resetsAt': nowSecs + (60 + i * 15) * 60,
                'exhausted': i == 4,
                'risk': i == 4 ? 'critical' : (i == 3 ? 'warning' : 'normal'),
              },
              {
                'id': 'code-7d',
                'label': '本周',
                'remainingPercent': 68.0,
                'usedPercent': 32.0,
                'resetsAt': nowSecs + 86400 * 3,
                'exhausted': false,
                'risk': 'normal',
              },
            ],
          },
      ],
    });
    final store = CpaQuotaStore(api: api, agent: 'codex');
    await store.load(force: true);
    expect(api.calls, 1);

    await tester.pumpWidget(
      _wrap(CpaPoolCard(store: store, compact: true, now: () => DateTime.fromMillisecondsSinceEpoch(nowMs))),
    );
    await tester.pump();

    expect(find.text('可用 3/4'), findsOneWidget);
    // 4 個啟用帳號的 5h 已用：(15+15+85+100)/4 = 53.75 -> 54%；本周已用：32%。
    expect(find.text('5h 已用 54%'), findsOneWidget);
    expect(find.text('本周已用 32%'), findsOneWidget);
    expect(find.text('最快 1h 15m 后重置'), findsOneWidget);
    expect(find.textContaining('更新于 '), findsOneWidget);
    expect(find.text('5h'), findsNWidgets(3));
    expect(find.text('本周'), findsNWidgets(3));
    expect(find.text('pool-1@example.com'), findsOneWidget);
    expect(find.text('pool-4@example.com'), findsNothing);

    await tester.tap(find.text('展开其余 1 个账号（共 4 个）'));
    await tester.pump();
    expect(find.text('pool-4@example.com'), findsOneWidget);
    expect(find.text('已用尽'), findsOneWidget);
    expect(find.text('偏紧'), findsOneWidget);

    // 點擊隱私按鈕將帳號名打碼為首位＋末位＋郵箱域名。
    await tester.tap(find.bySemanticsLabel('隐藏账号名'));
    await tester.pump();
    expect(find.text('pool-1@example.com'), findsNothing);
    expect(find.text('p••••1@example.com'), findsOneWidget);
    expect(find.text('p••••4@example.com'), findsOneWidget);
    await _saveShot(tester, 'cpa_card_masked_light');

    // 再次點擊恢復明文顯示。
    await tester.tap(find.bySemanticsLabel('显示账号名'));
    await tester.pump();
    expect(find.text('pool-1@example.com'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('刷新账号池额度'));
    await tester.pump();
    expect(api.calls, 2);
  });

  testWidgets('CpaPoolCard 在深色模式與窄寬度下不溢位並顯示錯誤狀態', (tester) async {
    const nowMs = 1_800_000_000_000;
    final api = _FakeApi({
      'configured': true,
      'enabled': true,
      'provider': 'antigravity',
      'fetchedAt': nowMs,
      'error': 'CPA 管理密钥无效或无权限（HTTP 401）',
      'summary': {'total': 0, 'available': 0, 'warning': 0, 'exhausted': 0, 'disabled': 0},
      'accounts': <Map<String, dynamic>>[],
    });
    final store = CpaQuotaStore(api: api, agent: 'antigravity');
    await store.load(force: true);

    await tester.pumpWidget(
      _wrap(
        CpaPoolCard(store: store, compact: true, now: () => DateTime.fromMillisecondsSinceEpoch(nowMs)),
        dark: true,
        width: 280,
      ),
    );
    await tester.pump();

    expect(find.text('CPA 管理密钥无效或无权限（HTTP 401）'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _saveShot(tester, 'cpa_card_dark_err');
  });

  testWidgets('CpaPoolCard 支援展開單帳號多張重置卡並透過二段式確認核銷與自動刷新', (tester) async {
    const nowSecs = 1_800_000_000;
    const nowMs = nowSecs * 1000;
    final api = _FakeApi(
      {
        'configured': true,
        'enabled': true,
        'provider': 'codex',
        'fetchedAt': nowMs,
        'summary': {
          'total': 1,
          'available': 0,
          'warning': 0,
          'exhausted': 1,
          'disabled': 0,
          'minRemainingPercent': 0.0,
          'avgRemainingPercent': 0.0,
          'nextResetAt': nowSecs + 7200,
        },
        'accounts': [
          {
            'authIndex': '42',
            'label': 'team-reset@example.com',
            'provider': 'codex',
            'planType': 'team',
            'status': 'exhausted',
            'disabled': false,
            'unavailable': false,
            'risk': 'critical',
            'windows': [
              {
                'id': 'code-5h',
                'label': '5 小时',
                'remainingPercent': 0.0,
                'usedPercent': 100.0,
                'resetsAt': nowSecs + 7200,
                'exhausted': true,
                'risk': 'critical',
              },
              {
                'id': 'code-7d',
                'label': '本周',
                'remainingPercent': 62.0,
                'usedPercent': 38.0,
                'resetsAt': nowSecs + 86400 * 4,
                'exhausted': false,
                'risk': 'normal',
              },
            ],
            'resetCredits': {
              'available': 2,
              'credits': [
                {'id': 'crd-a', 'title': '月度重置卡', 'grantedAt': nowSecs - 86400 * 3, 'expiresAt': nowSecs + 86400 * 2},
                {'id': 'crd-b', 'title': '补偿重置卡', 'grantedAt': nowSecs - 86400},
              ],
            },
          },
        ],
      },
      resetsPayload: {
        'available': 2,
        'credits': [
          {'id': 'crd-a', 'title': '月度重置卡', 'grantedAt': nowSecs - 86400 * 3, 'expiresAt': nowSecs + 86400 * 2},
          {'id': 'crd-b', 'title': '补偿重置卡', 'grantedAt': nowSecs - 86400},
        ],
      },
      usePayload: {
        'outcome': 'reset',
        'resets': {
          'available': 1,
          'credits': [
            {'id': 'crd-b', 'title': '补偿重置卡', 'grantedAt': nowSecs - 86400},
          ],
        },
      },
    );

    final store = CpaQuotaStore(api: api, agent: 'codex');
    await store.load(force: true);

    await tester.pumpWidget(
      _wrap(
        CpaPoolCard(store: store, compact: false, now: () => DateTime.fromMillisecondsSinceEpoch(nowMs)),
        width: 390,
      ),
    );
    await tester.pump();

    // 預設不展開重置卡內容，也不在頂部顯示重置卡大膠囊；僅在帳號右側保留低調點擊入口。
    expect(find.text('重置卡 2 张'), findsNothing);
    expect(find.text('月度重置卡'), findsNothing);
    expect(find.textContaining('到期'), findsNothing);
    expect(find.bySemanticsLabel('重置卡 2 张'), findsOneWidget);

    // 點擊入口後才展開該帳號的重置卡清單並驗證到期日與「重新查询」。
    await tester.tap(find.bySemanticsLabel('重置卡 2 张'));
    await tester.pump();
    expect(find.text('可用 2 次'), findsOneWidget);
    expect(find.text('月度重置卡'), findsOneWidget);
    expect(find.text('补偿重置卡'), findsOneWidget);
    expect(find.textContaining('到期'), findsOneWidget);
    expect(find.text('不会过期'), findsOneWidget);
    expect(find.text('使用'), findsNWidgets(2));

    await tester.tap(find.text('重新查询'));
    await tester.pumpAndSettle();
    expect(api.calls, 2); // 初始 load + 單帳號重置卡重查

    // 點擊第一張重置卡的「使用」→ 展開二段確認條，尚未送出 POST。
    await tester.tap(find.text('使用').first);
    await tester.pump();
    expect(api.postCalls, isEmpty);
    expect(find.textContaining('使用后将立即重置该账号额度'), findsOneWidget);
    expect(find.text('确认使用'), findsOneWidget);
    await _saveShot(tester, 'cpa_card_resets_light');

    // 同樣在深色模式下截圖檢視重置卡與雙環對比度。
    await tester.pumpWidget(
      _wrap(
        CpaPoolCard(
          key: const ValueKey('dark-resets'),
          store: store,
          compact: false,
          now: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
        ),
        dark: true,
        width: 390,
      ),
    );
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('重置卡 2 张'));
    await tester.pump();
    await tester.tap(find.text('使用').first);
    await tester.pump();
    await _saveShot(tester, 'cpa_card_resets_dark');

    // 600ms 防誤觸保護內點擊「确认使用」不送出，滿 600ms 後再點才呼叫 POST 核銷並更新剩餘張數且觸發刷新。
    await tester.tap(find.text('确认使用'));
    await tester.pump();
    expect(api.postCalls, isEmpty);
    await tester.pump(const Duration(milliseconds: 650));
    await tester.tap(find.text('确认使用'));
    await tester.pumpAndSettle();

    expect(api.postCalls, hasLength(1));
    expect(api.postCalls.first.$1, '/agents/codex/cpa/resets/use');
    expect(api.postCalls.first.$2, {'authIndex': '42', 'creditId': 'crd-a'});
    expect(find.textContaining('已重置额度，剩余 1 张'), findsOneWidget);
    expect(api.calls, 3); // 初始 load + 重置卡重查 + 核銷後自動刷新
    expect(tester.takeException(), isNull);
  });

  testWidgets('尚未手动查询时显示「查询额度」按钮，点击后才带 refresh=1 查询，配置保存后也不自动刷新 CPA', (tester) async {
    const nowSecs = 1_800_000_000;
    const nowMs = nowSecs * 1000;
    final api = _FakeApi({
      'configured': true,
      'enabled': true,
      'provider': 'codex',
      'fetchedAt': 0,
      'cached': false,
      'summary': {'total': 0, 'available': 0, 'warning': 0, 'exhausted': 0, 'disabled': 0},
      'accounts': <Map<String, dynamic>>[],
    });
    final store = CpaQuotaStore(api: api, agent: 'codex');
    addTearDown(store.dispose);

    // 預設載入只讀取服務端持久化狀態，不帶 refresh=1。
    await store.load(force: true);
    expect(api.getPaths, ['/agents/codex/cpa/quota']);

    // 保存設定後呼叫 invalidateAndReload 同樣不帶 refresh=1。
    await store.invalidateAndReload(force: true);
    expect(api.getPaths, ['/agents/codex/cpa/quota', '/agents/codex/cpa/quota']);

    await tester.pumpWidget(
      _wrap(CpaPoolCard(store: store, compact: true, now: () => DateTime.fromMillisecondsSinceEpoch(nowMs))),
    );
    await tester.pump();

    expect(find.text('尚未查询账号池额度，仅在手动点击时从 CPA 获取'), findsOneWidget);
    expect(find.text('当前筛选下没有账号记录'), findsNothing);
    expect(find.text('查询额度'), findsOneWidget);

    // 點擊「查询额度」後送出 ?refresh=1，回傳結果中無 resetCredits 的 Codex 帳號不顯示重置卡按鈕。
    api.payload = {
      'configured': true,
      'enabled': true,
      'provider': 'codex',
      'fetchedAt': nowMs,
      'cached': false,
      'summary': {
        'total': 1,
        'available': 1,
        'warning': 0,
        'exhausted': 0,
        'disabled': 0,
        'minRemainingPercent': 80.0,
        'avgRemainingPercent': 80.0,
      },
      'accounts': [
        {
          'authIndex': 'cx-1',
          'label': 'native@example.com',
          'provider': 'codex',
          'planType': 'team',
          'status': 'ok',
          'disabled': false,
          'unavailable': false,
          'risk': 'normal',
          'windows': [
            {
              'id': 'code-5h',
              'label': '5 小时',
              'remainingPercent': 80.0,
              'usedPercent': 20.0,
              'exhausted': false,
              'risk': 'normal',
            },
          ],
        },
      ],
    };

    await tester.tap(find.text('查询额度'));
    await tester.pumpAndSettle();

    expect(api.getPaths.last, '/agents/codex/cpa/quota?refresh=1');
    expect(find.text('native@example.com'), findsOneWidget);
    expect(find.text('可用 1/1'), findsOneWidget);
    expect(find.bySemanticsLabel('查询重置卡'), findsNothing);

    // 後續手動刷新失敗時保留既有持久化帳號並顯示錯誤訊息。
    api.payload = {
      'configured': true,
      'enabled': true,
      'provider': 'codex',
      'fetchedAt': nowMs + 5000,
      'cached': false,
      'error': '无法连接 CPA 服务',
      'summary': {'total': 0, 'available': 0, 'warning': 0, 'exhausted': 0, 'disabled': 0},
      'accounts': <Map<String, dynamic>>[],
    };
    await tester.tap(find.bySemanticsLabel('刷新账号池额度'));
    await tester.pumpAndSettle();

    expect(find.text('无法连接 CPA 服务'), findsOneWidget);
    expect(find.text('native@example.com'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
