import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/cpa_quota.dart';
import 'package:tap_code/logic/limit_resets.dart';

void main() {
  test('解析 CPA 設定、TestResult 與隱私馬賽克遮罩', () {
    final empty = CpaConfig.fromJson(const {'enabled': false, 'url': '', 'provider': '', 'hasKey': false});
    expect(empty.configured, isFalse);

    final ready = CpaConfig.fromJson(const {
      'enabled': true,
      'url': 'http://127.0.0.1:8317',
      'provider': 'codex',
      'hasKey': true,
    });
    expect(ready.configured, isTrue);
    expect(cpaHostOf(ready.url), '127.0.0.1:8317');
    expect(cpaProviderLabel(ready.provider), 'Codex');

    final okTest = CpaTestResult.fromJson(const {
      'ok': true,
      'totalAccounts': 5,
      'matchedAccounts': 3,
      'apiVersion': 'v0',
    });
    expect(okTest.ok, isTrue);
    expect(okTest.totalAccounts, 5);
    expect(okTest.matchedAccounts, 3);
    expect(okTest.message, '连接成功');

    final failTest = CpaTestResult.fromJson(const {
      'ok': false,
      'totalAccounts': 0,
      'matchedAccounts': 0,
      'error': '管理密钥认证失败（HTTP 401）',
    });
    expect(failTest.ok, isFalse);
    expect(failTest.error, '管理密钥认证失败（HTTP 401）');

    expect(cpaMaskLabel('alex.wang@example.com'), 'a••••g@example.com');
    expect(cpaMaskLabel('a@example.com'), 'a••••@example.com');
    expect(cpaMaskLabel('codex-pool-01'), 'c••••1');
    expect(cpaMaskLabel('ab'), '••••');
  });

  test('解析後端真實帳號池快照（authIndex、ok/risk、Unix 秒 resetsAt 與刷新時間）', () {
    const nowSecs = 1_800_000_000;
    const nowMs = nowSecs * 1000;
    final snap = CpaPoolSnapshot.fromJson(const {
      'configured': true,
      'enabled': true,
      'provider': 'codex',
      'fetchedAt': nowMs,
      'summary': {
        'total': 2,
        'available': 2,
        'warning': 1,
        'exhausted': 0,
        'disabled': 0,
        'minRemainingPercent': 18.0,
        'avgRemainingPercent': 54.0,
        'nextResetAt': nowSecs + 5400,
      },
      'accounts': [
        {
          'authIndex': '0',
          'label': 'team@example.com',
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
              'remainingPercent': 90.0,
              'usedPercent': 10.0,
              'resetsAt': nowSecs + 5400,
              'exhausted': false,
              'risk': 'normal',
            },
            {
              'id': 'code-7d',
              'label': '本周',
              'remainingPercent': 72.0,
              'usedPercent': 28.0,
              'resetsAt': nowSecs + 86400 * 3,
              'exhausted': false,
              'risk': 'normal',
            },
          ],
        },
        {
          'authIndex': '1',
          'label': 'low@example.com',
          'provider': 'codex',
          'status': 'ok',
          'disabled': false,
          'unavailable': false,
          'risk': 'warning',
          'windows': [
            {
              'id': 'code-5h',
              'label': '5 小时',
              'remainingPercent': 18.0,
              'usedPercent': 82.0,
              'resetsAt': nowSecs + 1200,
              'exhausted': false,
              'risk': 'warning',
            },
          ],
        },
      ],
    });
    expect(snap.active, isTrue);
    expect(snap.accounts.length, 2);
    expect(snap.accounts[0].id, '0');
    expect(cpaStatusLabel(snap.accounts[0].status, risk: snap.accounts[0].risk), '可用');
    expect(cpaStatusLabel(snap.accounts[1].status, risk: snap.accounts[1].risk), '偏紧');
    expect(cpaStatusLabel('cooldown'), '冷却中');
    expect(cpaResetShort(snap.summary.nextResetAtMs, null, nowMs), '1h 30m');
    expect(cpaResetShort(snap.accounts[0].windows[0].resetsAtMs, null, nowMs), '1h 30m');
    expect(cpaResetShort(nowMs - 1000, null, nowMs), '已重置');
    expect(cpaFetchedLabel(nowMs, DateTime.fromMillisecondsSinceEpoch(nowMs)), startsWith('更新于 '));

    final usage = cpaPoolUsage(snap);
    expect(usage.shortUsedPercent, closeTo(46.0, 0.01));
    expect(usage.weekUsedPercent, closeTo(28.0, 0.01));

    final limits = cpaPoolLimits(snap);
    expect(limits, hasLength(2));
    expect(limits[0].kind, 'five_hour');
    expect(limits[0].usedPercent, closeTo(46.0, 0.01));
    expect(limits[0].resetsAt, nowSecs + 1200);
    expect(limits[1].kind, 'seven_day');
    expect(limits[1].usedPercent, closeTo(28.0, 0.01));
    expect(limits[1].resetsAt, nowSecs + 86400 * 3);

    // 無帳號明細時回退為單條 cpa_pool（與卡片平均已用同口徑）。
    final fallbackSnap = CpaPoolSnapshot.fromJson(const {
      'configured': true,
      'enabled': true,
      'fetchedAt': nowMs,
      'summary': {
        'total': 2,
        'available': 1,
        'warning': 0,
        'exhausted': 1,
        'disabled': 0,
        'avgRemainingPercent': 41.0,
        'nextResetAt': nowSecs + 3600,
      },
      'accounts': <Object?>[],
    });
    final fallbackLimits = cpaPoolLimits(fallbackSnap);
    expect(fallbackLimits, hasLength(1));
    expect(fallbackLimits.first.kind, 'cpa_pool');
    expect(fallbackLimits.first.usedPercent, closeTo(59.0, 0.01));
    expect(cpaPoolUsage(fallbackSnap).overallUsedPercent, closeTo(59.0, 0.01));
  });

  test('解析帳號內嵌重置卡與核銷結果', () {
    const nowSecs = 1_800_000_000;
    final acc = CpaAccountQuota.fromJson(const {
      'authIndex': '7',
      'label': 'team@example.com',
      'provider': 'codex',
      'status': 'ok',
      'windows': <Object?>[],
      'resetCredits': {
        'available': 2,
        'credits': [
          {'id': 'crd-1', 'title': '月度重置卡', 'grantedAt': nowSecs - 86400, 'expiresAt': nowSecs + 86400},
          {'id': 'crd-2', 'grantedAt': nowSecs - 3600},
        ],
      },
    });
    expect(acc.resetCredits?.available, 2);
    expect(acc.resetCredits?.credits, hasLength(2));
    expect(acc.resetCredits?.credits.first.id, 'crd-1');
    expect(acc.resetCredits?.credits.first.title, '月度重置卡');

    final useRes = CpaUseResetResult.fromJson(const {
      'outcome': 'reset',
      'resets': {
        'available': 1,
        'credits': [
          {'id': 'crd-2'},
        ],
      },
    });
    expect(useRes.outcome, ResetOutcome.reset);
    expect(useRes.resets?.available, 1);
    expect(useRes.resets?.credits, hasLength(1));
  });
}
