// 搬自 web/src/usage.test.ts 與 sessionUsage.test.ts（同樣的預期值；formatHitRate 沒搬）。網頁端直接寫物件的
// 地方這裡照後端送來的 JSON 讀（fromJson）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/usage.dart';

void main() {
  group('用量數字格式', () {
    test('美元金額', () {
      expect(formatUsd(0), r'$0');
      expect(formatUsd(0.004), r'<$0.01');
      expect(formatUsd(1.2), r'$1.20');
      expect(formatUsd(99.994), r'$99.99');
      expect(formatUsd(4012.2), r'$4,012');
    });

    test('拆開的小項花費多留一位', () {
      expect(formatPartUsd(0), r'$0');
      expect(formatPartUsd(0.0004), r'<$0.001');
      expect(formatPartUsd(0.0042), r'$0.004');
      expect(formatPartUsd(0.39), r'$0.39');
    });

    test('日期與刻度', () {
      expect(shortDate('2026-10-05'), '10/5');
      expect(niceCeiling(0), 1);
      expect(niceCeiling(1000), 1000);
      expect(niceCeiling(1001), 2000);
      expect(niceCeiling(2300000), 2500000);
      expect(niceCeiling(7), 10);
    });
  });

  // 搬自 web/src/usage.test.ts 的 token 數。
  test('token 數取三位有效數字', () {
    expect(formatTokens(0), '0');
    expect(formatTokens(-5), '0');
    expect(formatTokens(999), '999');
    expect(formatTokens(999.5), '1k');
    expect(formatTokens(1234), '1.23k');
    expect(formatTokens(12345), '12.3k');
    expect(formatTokens(123456), '123k');
    expect(formatTokens(999500), '1M');
    expect(formatTokens(45600000), '45.6M');
    expect(formatTokens(13747324166), '13.7B');
  });

  test('整數加千分位；分鐘、小時、天加「前」', () {
    expect(formatCount(4012.4), '4,012');
    final now = DateTime(2026, 11, 11, 12).millisecondsSinceEpoch;
    expect(timeAgo(now - 3 * 60000, now), '3分钟前');
  });

  group('每日用量', () {
    test('跨月補齊每一天，不受這台裝置的時區影響', () {
      expect(dateRange('2026-09-29', '2026-10-02'), ['2026-09-29', '2026-09-30', '2026-10-01', '2026-10-02']);
      expect(dateRange('2026-10-02', '2026-10-01'), isEmpty);
    });

    test('合併兩個 CLI，只有 Claude Code 有費用', () {
      final series = dailySeries(
        from: '2026-10-13',
        to: '2026-10-15',
        days: [
          UsageDay.fromJson({
            'date': '2026-10-13',
            'agent': 'codex',
            'input': 5,
            'output': 1,
            'cacheRead': 10,
            'cacheWrite': 0,
          }),
          UsageDay.fromJson({
            'date': '2026-10-15',
            'agent': 'claude',
            'input': 1,
            'output': 20,
            'cacheRead': 300,
            'cacheWrite': 40,
            'costUsd': 0.5,
          }),
          UsageDay.fromJson({
            'date': '2026-10-15',
            'agent': 'codex',
            'input': 7,
            'output': 2,
            'cacheRead': 0,
            'cacheWrite': 0,
          }),
          UsageDay.fromJson({
            'date': '2026-09-01',
            'agent': 'claude',
            'input': 1,
            'output': 1,
            'cacheRead': 1,
            'cacheWrite': 1,
          }),
        ],
      );
      expect([for (final point in series) point.date], ['2026-10-13', '2026-10-14', '2026-10-15']);
      final first = series[0];
      expect([first.input, first.output, first.cacheRead, first.cacheWrite, first.costUsd], [5, 1, 10, 0, null]);
      expect(series[1].costUsd, isNull);
      final last = series[2];
      expect([last.input, last.output, last.cacheRead, last.cacheWrite, last.costUsd], [8, 22, 300, 40, 0.5]);
      expect(totalTokens(last), 370);
    });
  });

  group('專案', () {
    UsageProject project(Map<String, Object> patch) => UsageProject.fromJson({
      'agent': 'claude',
      'cwd': '/work/app',
      'input': 0,
      'output': 0,
      'cacheRead': 0,
      'cacheWrite': 0,
      'sessions': 1,
      ...patch,
    });

    test('同一目錄的兩個 CLI 合併成一列', () {
      final rows = mergeProjects([
        project({'output': 10, 'costUsd': 1.5}),
        project({'agent': 'codex', 'output': 30, 'sessions': 2}),
        project({'cwd': '/work/other', 'output': 100}),
      ]);
      expect(
        [for (final row in rows) (row.cwd, row.agents, row.sessions, row.tokens, row.costUsd)].toString(),
        [
          ('/work/other', ['claude'], 1, 100, null),
          ('/work/app', ['claude', 'codex'], 3, 40, 1.5),
        ].toString(),
      );
    });

    test('目錄名稱與縮短的上層路徑', () {
      expect(splitPath('/srv/projects/demo'), (name: 'demo', parent: '/srv/projects'));
      expect(splitPath('/root/.local/share/codeg/work/abc/'), (name: 'abc', parent: '…/codeg/work'));
      expect(splitPath('/srv'), (name: 'srv', parent: '/'));
      expect(splitPath(''), (name: '', parent: ''));
    });
  });

  group('會話用量', () {
    test('路徑帶上會話 ID 與時區（比 UTC 快幾分鐘）', () {
      expect(
        sessionUsagePath('0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11', 480),
        '/sessions/0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11/usage?tz=480',
      );
      expect(sessionUsagePath('a/b?c', -300), '/sessions/a%2Fb%3Fc/usage?tz=-300');
      // 預設用這台裝置的時區，與用量統計送的值相同。
      expect(sessionUsagePath('x'), '/sessions/x/usage?tz=${DateTime.now().timeZoneOffset.inMinutes}');
      expect(sessionUsagePath('x', -0), '/sessions/x/usage?tz=0');
    });

    test('token 構成依固定順序列出數量與比例', () {
      final parts = tokenParts(const UsageTokens(input: 10, output: 30, cacheRead: 900, cacheWrite: 60));
      expect(
        [for (final part in parts) (part.key, part.label, part.value, part.share)],
        [
          ('input', '输入', 10, 0.01),
          ('output', '输出', 30, 0.03),
          ('cacheRead', '缓存读取', 900, 0.9),
          ('cacheWrite', '缓存写入', 60, 0.06),
        ],
      );
      expect([for (final part in tokenParts(const UsageTokens())) part.share], [0, 0, 0, 0]);
    });

    test('比例不把一點點四捨五入成 0% 或 100%', () {
      expect(formatShare(0), '0%');
      expect(formatShare(double.nan), '0%');
      expect(formatShare(0.0004), '<1%');
      expect(formatShare(0.01), '1%');
      expect(formatShare(0.344), '34%');
      expect(formatShare(0.9951), '>99%');
      expect(formatShare(1), '100%');
    });

    test('相對時間補上「前」', () {
      final now = DateTime.parse('2026-10-15T10:00:00Z').millisecondsSinceEpoch;
      expect(timeAgo(now - 20000, now), '刚刚');
      expect(timeAgo(now - 5 * 60000, now), '5分钟前');
      expect(timeAgo(now - 3 * 3600000, now), '3小时前');
      expect(timeAgo(now - 2 * 86400000, now), '2天前');
      expect(timeAgo(DateTime.parse('2026-09-01T04:00:00Z').millisecondsSinceEpoch, now), isNot(endsWith('前')));
    });

    test('讀後端送來的報告', () {
      final report = SessionUsageReport.fromJson({
        'generatedAt': 5,
        'total': {'input': 1200, 'output': 300, 'cacheRead': 24000, 'cacheWrite': 0, 'costUsd': 0.0234},
        'byModel': [
          {'agent': 'claude', 'model': 'claude-opus-5-5', 'messages': 2, 'input': 1, 'output': 2},
        ],
        'conversations': [],
        'costPartial': true,
      });
      expect(totalTokens(report.total), 25500);
      expect(report.total.costUsd, 0.0234);
      expect(report.byModel.single.model, 'claude-opus-5-5');
      expect(report.costPartial, isTrue);
    });
  });
}
