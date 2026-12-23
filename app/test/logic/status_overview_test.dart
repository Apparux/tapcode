// 搬自 web/src/statusOverview.test.ts：同一批案例、同樣的預期值。quotaLines（滑過時每個 CLI 一行）網頁端除了測試沒有
// 地方用，沒有搬，那一行省略。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/limits.dart';
import 'package:tap_code/logic/status_overview.dart';

/// 網頁端的 `{ id, status: 'running', agent: 'claude', ...fields }`。
Session session(String id, Json fields) => Session.fromJson({
  'id': id,
  'projectId': 'p',
  'title': id,
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': 0,
  'status': 'running',
  'exitCode': null,
  ...fields,
});

Json cli(String state) => {
  'cli': {'state': state, 'since': 0},
};

void main() {
  group('整体状况的摘要', () {
    test('幾個在工作、哪幾個在等你；結束的、隱藏的、團隊成員的、閒著的不算', () {
      final counts = workCounts([
        session('a', cli('busy')),
        session('b', cli('background')),
        session('c', cli('waiting')),
        session('d', cli('idle')),
        session('e', {'status': 'exited', ...cli('busy')}),
        session('f', {'hiddenAt': 1, ...cli('busy')}),
        session('g', {'teamId': 'team-1', ...cli('waiting')}),
        session('h', {'teamId': 'team-1', ...cli('busy')}),
      ]);
      expect(counts.working, 2);
      expect(counts.waiting.map((item) => item.id).toList(), ['c']);
      expect(
        waitingSessions(
          [
            session('c', cli('waiting')),
            session('w2', cli('waiting')),
            session('g', {'teamId': 'team-1', ...cli('waiting')}),
          ],
          activeId: 'c',
          excludeActive: true,
        ).map((item) => item.id).toList(),
        ['w2'],
      );
    });

    test('額度：寫用得最多的那個時間窗，滑過時每個 CLI 一行', () {
      final windows = [
        const Pace(agent: 'claude', kind: 'five_hour', usedPercent: 42.4, windowMinutes: 300, lasts: true, at: 0),
        const Pace(agent: 'claude', kind: 'seven_day', usedPercent: 18, windowMinutes: 10080, lasts: true, at: 0),
        const Pace(agent: 'codex', kind: 'primary', usedPercent: 71.6, windowMinutes: 300, lasts: false, at: 0),
      ];
      final most = tightest(windows)!;
      expect([most.agent, percent(most)], ['codex', 72]);
      // quotaLines 沒有搬（'Claude Code：5 小时 42%、本周 18%\nCodex：5 小时 72%'）。
      expect(quotaText(most), '5 小时额度 72%');
      expect(quotaText(const Limit(kind: 'seven_day_opus', usedPercent: 71.6)), '本周 Opus 额度 72%');
      expect(quotaText(const Limit(kind: 'spend_limit', usedPercent: 71.6)), '花费上限 72%');
      expect(tightest([]), isNull);
      expect(percent(const Limit(kind: 'primary', usedPercent: 130, windowMinutes: 300)), 100);
    });
  });

  group('整体状况的状态钮', () {
    Pace pace(String agent, String kind, double usedPercent, [int? windowMinutes]) =>
        Pace(agent: agent, kind: kind, usedPercent: usedPercent, windowMinutes: windowMinutes, lasts: true, at: 0);

    test('額度兩圈：外圈取所有 CLI 裡用得最多的短時間窗，內圈取長的；沒有的那一圈不畫', () {
      final ring = quotaRing([
        pace('claude', 'five_hour', 42, 300),
        pace('claude', 'seven_day', 18, 10080),
        pace('codex', 'primary', 72, 300),
        pace('codex', 'secondary', 9, 10080),
        pace('claude', 'seven_day_opus', 30),
      ]);
      expect([ring.short?.agent, ring.short?.kind], ['codex', 'primary']);
      expect([ring.long?.agent, ring.long?.kind], ['claude', 'seven_day_opus']);
      // 沒寫時間長度時照種類分：five_hour、primary 是短的，其餘（花費上限、每月）是長的。
      expect(quotaRing([pace('claude', 'five_hour', 5)]).long, isNull);
      expect(quotaRing([pace('claude', 'spend_limit', 50)]).short, isNull);
      expect(quotaRing([pace('codex', 'monthly', 40, 43200)]).long?.kind, 'monthly');
      expect(quotaRing([]), (short: null, long: null));
    });

    test('滑過寫的那一句：要緊的先寫，沒有的不寫；重置時間寫在第一圈後面', () {
      final arcs = [pace('claude', 'five_hour', 37, 300), pace('claude', 'seven_day', 12, 10080)];
      expect(
        statusSummary(working: 2, waiting: 1, arcs: arcs, cost: r'$0.17'),
        r'1 个等你 · 2 个在工作 · 5 小时额度 37% · 本周额度 12% · 今天 $0.17',
      );
      expect(
        statusSummary(working: 0, waiting: 0, arcs: [...arcs, pace('claude', 'seven_day_fable', 5)], reset: '2 小时后重置'),
        '5 小时额度 37%（2 小时后重置） · 本周额度 12% · 本周 Fable 额度 5%',
      );
      expect(statusSummary(working: 0, waiting: 0, arcs: []), '');
    });
  });

  group('额度圈旁边的两行数字', () {
    const short = Limit(kind: 'five_hour', usedPercent: 36);
    const week = Limit(kind: 'seven_day', usedPercent: 10);
    const fable = Limit(kind: 'seven_day_fable', usedPercent: 100);
    List<String> values(RingParts parts) =>
        stackedQuota(parts).map((line) => '${line.limit.kind}${line.model ? '*' : ''}').toList();

    test('上面 5 小时、下面本周；只有一个时间窗时只有一行', () {
      expect(values(const RingParts(short: short, week: week)), ['five_hour', 'seven_day']);
      expect(values(const RingParts(short: short)), ['five_hour']);
      expect(values(const RingParts(week: week)), ['seven_day']);
      expect(values(const RingParts()), <String>[]);
    });

    test('模型自己的每周额度用得比整个方案的本周多：下面写它（标成模型的）', () {
      expect(values(const RingParts(short: short, week: week, model: fable)), ['five_hour', 'seven_day_fable*']);
      expect(
        values(
          const RingParts(
            short: short,
            week: Limit(kind: 'seven_day', usedPercent: 100),
            model: Limit(kind: 'seven_day_fable', usedPercent: 40),
          ),
        ),
        ['five_hour', 'seven_day'],
      );
      expect(values(const RingParts(short: short, model: fable)), ['five_hour', 'seven_day_fable*']);
    });
  });
}
