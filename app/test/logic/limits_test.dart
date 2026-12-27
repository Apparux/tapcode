// 搬自 web/src/limits.test.ts：同一批案例、同樣的預期值。只搬了 limits.dart 有的函式的部分；resetClock、weeklyLimit、
// limitShort、paceText、spendText（額度小框才用）還沒搬，那幾行與「額度的速度」整組做小框時一起補上。
// 時間照這台裝置所在的時區：預期值用本地時間建構，在任何時區跑都一樣。
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/limits.dart';
import 'package:tap_code/logic/transcript.dart';

Limit limit(String kind, double usedPercent, {int? resetsAt, int? windowMinutes, int? at}) =>
    Limit(kind: kind, usedPercent: usedPercent, resetsAt: resetsAt, windowMinutes: windowMinutes, at: at);

void main() {
  test('訂閱額度使用官方群組名稱，狀態列預設 Gemini，面板可列出全部', () {
    final line = {
      'at': 1000,
      'rate_limits': {
        '3p-5h': {'used_percentage': 10, 'window_minutes': 300},
        '3p-weekly': {'used_percentage': 20, 'window_minutes': 10080},
        'gemini-5h': {'used_percentage': 25, 'window_minutes': 300, 'resets_at': 2000},
        'gemini-weekly': {'used_percentage': 40, 'window_minutes': 10080},
      },
    };
    final limits = limitsOf(line);
    expect(limits, hasLength(4));
    expect(limits.map(limitLabel), ['Claude and GPT · 5 小时', 'Claude and GPT · 本周', 'Gemini · 5 小时', 'Gemini · 本周']);
    for (final model in [null, '', 'Unknown model', 'Gemini 4 Carbon (Medium)', 'Claude Opus', 'GPT']) {
      final ring = statusRing(limits, model);
      expect(ring.short?.kind, 'gemini-5h', reason: 'model=$model');
      expect(ring.week?.kind, 'gemini-weekly', reason: 'model=$model');
      expect(ring.main?.usedPercent, 40);
    }
    expect(limits.first.windowMinutes, 300);
    expect(limits.where((limit) => limit.kind == 'gemini-5h').single.resetsAt, 2000);
  });

  test('Gemini 缺少時間窗時不混用群組，完全未回報時仍顯示可用額度', () {
    final third = [limit('3p-5h', 80, windowMinutes: 300), limit('3p-weekly', 90, windowMinutes: 10080)];
    final partial = statusRing([...third, limit('gemini-weekly', 25, windowMinutes: 10080)], 'Claude Opus');
    expect(partial.short, isNull);
    expect(partial.week?.kind, 'gemini-weekly');
    final fallback = statusRing(third, 'Gemini 4 Carbon (Medium)');
    expect(fallback.short?.kind, '3p-5h');
    expect(fallback.week?.kind, '3p-weekly');
    expect(fallback.main?.usedPercent, 90);
  });

  group('limits', () {
    test('statusLine 的 rate_limits 優先，沒有時用紀錄裡的額度', () {
      final line = {
        'rate_limits': {
          'five_hour': {'used_percentage': 42, 'resets_at': 100},
        },
      };
      expect(limitsOf(line, null), [limit('five_hour', 42, resetsAt: 100)]);
      final status = CliStatus(limits: [PlanLimit(kind: 'primary', usedPercent: 10, windowMinutes: 10080)]);
      expect(limitsOf({'rate_limits': <String, dynamic>{}}, status).map(limitLabel).toList(), ['本周']);
    });

    test('重設時間：剩多久與本機時刻', () {
      final now = DateTime(2026, 10, 15, 10, 0).millisecondsSinceEpoch;
      final later = now ~/ 1000 + 2 * 3600 + 30 * 60;
      expect(resetText(later, now), '2 小时 30 分后重置');
      // resetClock（「今天 12:30」「10/16 12:30」）還沒搬。
    });
  });

  group('每週額度', () {
    test('狀態列只放整個方案的每週額度；各模型自己的每週額度只在詳情裡', () {
      // weeklyLimit、limitShort 還沒搬；這裡只有名稱那一行。
      expect(limitLabel(limit('seven_day_fable', 1)), '本周 Fable');
    });
  });

  group('狀態列的額度圈', () {
    List<String> kinds(StatusRing ring) => ring.arcs.map((limit) => limit.kind).toList();

    test('5 小時、整個方案的本週、這個模型自己的本週（Fable 用完時才出現）；數字寫用得最多的', () {
      final limits = [
        limit('seven_day_fable', 100),
        limit('seven_day', 12),
        limit('five_hour', 37),
        limit('seven_day_opus', 50),
        limit('spend_limit', 99),
      ];
      final fable = statusRing(limits, 'claude-fable-5-1');
      expect(kinds(fable), ['five_hour', 'seven_day', 'seven_day_fable']);
      // 外圈是本週、內圈是 5 小時，Fable 畫在外圈上逆時針那一段。
      expect([fable.week?.kind, fable.short?.kind, fable.model?.kind], ['seven_day', 'five_hour', 'seven_day_fable']);
      expect(fable.main?.kind, 'seven_day_fable');
      // 用的不是 Fable 時不畫 Fable 那一圈；花費上限不畫。
      final sonnet = statusRing(limits, 'claude-sonnet-5-5');
      expect(kinds(sonnet), ['five_hour', 'seven_day']);
      expect(sonnet.main?.kind, 'five_hour');
    });

    test('Codex 的短期與本週；沒有本週時取本月這類較長的；只有一個時只畫一圈；都沒有就不畫', () {
      expect(
        kinds(statusRing([limit('secondary', 9, windowMinutes: 10080), limit('primary', 72, windowMinutes: 300)])),
        ['primary', 'secondary'],
      );
      expect(kinds(statusRing([limit('monthly', 40, windowMinutes: 43200), limit('primary', 5, windowMinutes: 300)])), [
        'primary',
        'monthly',
      ]);
      expect(kinds(statusRing([limit('seven_day', 3)])), ['seven_day']);
      final empty = statusRing([]);
      expect([empty.short, empty.week, empty.model, empty.arcs, empty.main], [null, null, null, isEmpty, null]);
    });
  });

  group('重設倒數', () {
    test('不會出現 60 分', () {
      expect(resetText(3 * 3600, 30000), '3 小时后重置');
      expect(resetText(600, 0), '10 分后重置');
    });
  });

  group('各 CLI 的額度', () {
    test('伺服器記著的時間窗一律照伺服器，沒有的才用會話自己的', () {
      final recorded = agentLimits([
        const Pace(agent: 'claude', kind: 'five_hour', usedPercent: 3, at: 1000, lasts: false),
        const Pace(agent: 'claude', kind: 'seven_day', usedPercent: 20, at: 1000, lasts: false),
        const Pace(agent: 'codex', kind: 'primary', usedPercent: 5, at: 3000, lasts: false),
      ], 'claude');
      // 會話閒著時重畫，時間比較新，數字卻是重置前的。
      for (final at in [500, 2000, null]) {
        final merged = mergeLimits([limit('five_hour', 100, at: at)], recorded);
        expect(merged.map((limit) => [limit.kind, limit.usedPercent]).toList(), [
          ['five_hour', 3],
          ['seven_day', 20],
        ]);
      }
      expect(mergeLimits([], recorded), hasLength(2));
      expect(mergeLimits([limit('spend_limit', 9, at: 1)], recorded).last.kind, 'spend_limit');
      expect(mergeLimits([limit('spend_limit', 9)], []), hasLength(1));
    });

    test('推來的額度沿用讀到的花費：數字與速度照推來的，換了時間窗就不沿用', () {
      Pace pace(double used, int resetsAt, {double? perHour, double? spent}) => Pace(
        agent: 'claude',
        kind: 'five_hour',
        usedPercent: used,
        resetsAt: resetsAt,
        perHour: perHour,
        lasts: true,
        at: 0,
        spentUsd: spent,
      );
      final loaded = [pace(40, 9000, perHour: 5, spent: 4.2)];
      final same = withSpent([pace(41, 9060, perHour: 8)], loaded).single;
      expect((same.usedPercent, same.resetsAt, same.perHour, same.spentUsd), (41, 9060, 8, 4.2));
      // 推送已帶花費時也照讀到的（比較新）；讀到的沒有花費就保留推送的。
      expect(withSpent([pace(41, 9000, spent: 3.9)], loaded).single.spentUsd, 4.2);
      expect(withSpent([pace(41, 9000, spent: 3.9)], [pace(40, 9000)]).single.spentUsd, 3.9);
      expect(withSpent([pace(1, 27000)], loaded).single.spentUsd, isNull);
      expect(withSpent([], loaded), loaded);
    });

    test('過了重設時間的當作重新開始', () {
      const now = 10000000;
      final [past, future] = currentLimits([
        limit('five_hour', 100, resetsAt: now ~/ 1000 - 1),
        limit('seven_day', 30, resetsAt: now ~/ 1000 + 60),
      ], now);
      expect([past.usedPercent, past.reset], [0, true]);
      // 網頁端是 undefined：這裡沒有重新開始的是 false。
      expect(future.reset, isFalse);
    });
  });
  // 搬自 web/src/limits.test.ts 的重設時刻與「額度的速度」。
  test('重設的本機時刻', () {
    final now = DateTime(2026, 10, 15, 10, 0);
    final later = now.millisecondsSinceEpoch ~/ 1000 + 2 * 3600 + 30 * 60;
    expect(resetClock(later, now), '今天 12:30');
    expect(resetClock(later + 86400, now), '10/16 12:30');
  });

  group('額度的速度', () {
    Pace base({int? runsOutAt, bool lasts = false, double? spentUsd, double? budgetUsd, double? budgetPoints}) => Pace(
      agent: 'claude',
      kind: 'five_hour',
      usedPercent: 60,
      at: 0,
      runsOutAt: runsOutAt,
      lasts: lasts,
      spentUsd: spentUsd,
      budgetUsd: budgetUsd,
      budgetPoints: budgetPoints,
    );
    test('重置前會用完：多久後', () {
      expect(paceText(base(runsOutAt: 6000), 0), (text: '按目前速度约 1 小时 40 分后用完', warn: true));
      expect(paceText(base(runsOutAt: 1), 5000)?.text, '按目前速度已经用完');
    });
    test('用不完、算不出來', () {
      expect(paceText(base(lasts: true)), (text: '按目前速度，重置前用不完', warn: false));
      expect(paceText(base()), isNull);
      expect(paceText(null), isNull);
    });
    test('花了多少、約可花多少：這台機器看到的太少時說還在估算', () {
      expect(spendText(base(spentUsd: 12.3, budgetUsd: 1234.4, budgetPoints: 12)), r'已花 $12.30 · 约可花 $1,234');
      expect(spendText(base(spentUsd: 12.3, budgetPoints: 3)), r'已花 $12.30 · 可花多少还在估算');
      expect(spendText(base(spentUsd: 12.3)), r'已花 $12.30');
      expect(spendText(base()), isNull);
    });
  });

  group('同類型額度分組', () {
    test('Claude Code 與 Codex 的 5 小時與本週合併於同一方案群組且短窗在前；獨立模型與花費上限分開', () {
      final limits = [
        limit('seven_day', 12),
        limit('five_hour', 37),
        limit('seven_day_opus', 100),
        limit('spend_limit', 50),
      ];
      final groups = groupByLimitKind(limits, kindOf: (l) => l.kind, windowMinutesOf: (l) => l.windowMinutes);
      expect(groups.map((g) => (g.key, g.title, g.items.map((l) => l.kind).join(','))).toList(), [
        ('plan', null, 'five_hour,seven_day'),
        ('model:opus', null, 'seven_day_opus'),
        ('spend_limit', null, 'spend_limit'),
      ]);

      final codex = groupByLimitKind(
        [limit('secondary', 41, windowMinutes: 10080), limit('primary', 23, windowMinutes: 300)],
        kindOf: (l) => l.kind,
        windowMinutesOf: (l) => l.windowMinutes,
      );
      expect(codex, hasLength(1));
      expect(codex.single.items.map((l) => l.kind).toList(), ['primary', 'secondary']);
    });

    test('Antigravity 的 Gemini 與 Claude and GPT 各自合併 5h 與 weekly 為具名群組', () {
      final limits = [
        limit('gemini-weekly', 40, windowMinutes: 10080),
        limit('3p-weekly', 20, windowMinutes: 10080),
        limit('gemini-5h', 25, windowMinutes: 300),
        limit('3p-5h', 10, windowMinutes: 300),
      ];
      final groups = groupByLimitKind(limits, kindOf: (l) => l.kind, windowMinutesOf: (l) => l.windowMinutes);
      expect(groups.map((g) => (g.key, g.title, g.items.map((l) => l.kind).join(','))).toList(), [
        ('group:gemini', 'Gemini', 'gemini-5h,gemini-weekly'),
        ('group:3p', 'Claude and GPT', '3p-5h,3p-weekly'),
      ]);
      expect(limitGroupInfo('gemini-5h').subLabel, '5 小时');
      expect(limitGroupInfo('gemini-weekly').subLabel, '本周');
      expect(limitGroupInfo('3p-5h').subLabel, '5 小时');
      expect(limitGroupInfo('3p-weekly').subLabel, '本周');
    });
  });

  test('resetClock 未傳 now 時跟隨 clock.now()', () {
    final fixed = DateTime(2026, 10, 19, 10, 0);
    final sameDaySec = DateTime(2026, 10, 19, 12, 30).millisecondsSinceEpoch ~/ 1000;
    final otherDaySec = DateTime(2026, 10, 20, 12, 30).millisecondsSinceEpoch ~/ 1000;
    withClock(Clock.fixed(fixed), () {
      expect(resetClock(sameDaySec), '今天 12:30');
      expect(resetClock(otherDaySec), '10/20 12:30');
    });
  });
}
