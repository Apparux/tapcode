// 搬自 web/src/details.test.ts（roundReads、editTotals、headStatus、pathCandidates、shortId、dayTime 與「用量与上下文」的那幾個）：同一批案例、同樣的
// 預期值（網頁端的 undefined 是 null）。時刻用本地時間建構，在任何時區跑都一樣。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/index.dart' show cliOf;
import 'package:tap_code/cli/session.dart' show OptionOverride;
import 'package:tap_code/logic/context_detail.dart' show ContextDetail;
import 'package:tap_code/logic/details.dart';
import 'package:tap_code/logic/format.dart' show SessionState;
import 'package:tap_code/logic/limits.dart' show Limit;
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/usage.dart' show UsageModel, UsageTokens;

Item user(String key) => UserItem(key: key, text: key);
Item steer(String key) => UserItem(key: key, text: key, queued: true);
Item say(String key) => AssistantItem(key: key, text: key);
Item turn(String key, int ms) => TurnItem(key: key, ms: ms);

ToolStep tool(String id, String name, String summary, {List<String>? reads, String? cwd, bool? ok}) => ToolStep(
  key: 'k$id',
  id: id,
  name: name,
  summary: summary,
  cwd: cwd,
  reads: reads,
  result: ok == null ? null : ResultEvent(uuid: id, id: id, ok: ok),
);

Item read(String key, List<ToolStep> list) => StepsItem(key: key, steps: list);

void main() {
  usageMain();
  group('roundReads', () {
    test('只算最後一輪：Read 的路徑與 Codex 讀檔命令的分類，照先後、同一個只算一次，讀失敗的不算', () {
      final items = [
        user('u1'),
        read('s1', [tool('t1', 'Read', 'old.ts', ok: true)]),
        say('a1'),
        turn('d1', 1000),
        user('u2'),
        read('s2', [
          tool('t2', 'Read', 'src/b.ts', cwd: '/work/app/', ok: true),
          tool('t3', 'Bash', 'sed -n 1,80p src/c.ts', reads: ['src/c.ts', 'src/b.ts'], ok: true),
          tool('t4', 'Read', 'missing.ts', ok: false),
          tool('t5', 'Bash', 'npm test', ok: true),
        ]),
        // 工作中插進去的訊息不是新的一輪。
        steer('u3'),
        read('s3', [tool('t6', 'Read', '/etc/hosts', cwd: '/work/app')]),
      ];
      expect(roundReads(items), [
        (path: 'src/b.ts', full: '/work/app/src/b.ts'),
        (path: 'src/c.ts', full: null),
        (path: '/etc/hosts', full: null),
      ]);
    });

    test('最後一輪的提問還沒讀進來：讀進來的都算；沒讀過檔時是空的', () {
      expect(
        roundReads([
          read('s1', [tool('t1', 'Read', 'a.ts')]),
        ]),
        [(path: 'a.ts', full: null)],
      );
      expect(roundReads([user('u1'), say('a1')]), isEmpty);
    });
  });

  test('editTotals：成功的編輯照檔案算一次，加減行數加總', () {
    Item edit(String key, String path, bool ok, int added, int removed) => StepsItem(
      key: key,
      steps: [
        ToolStep(
          key: '$key.1',
          id: key,
          name: 'Edit',
          summary: path,
          result: ResultEvent(uuid: key, id: key, ok: ok, added: added, removed: removed),
        ),
      ],
    );
    expect(
      editTotals([
        edit('1', 'src/a.ts', true, 3, 1),
        edit('2', 'src/a.ts', true, 2, 0),
        edit('3', 'src/b.ts', true, 10, 0),
        edit('4', 'src/c.ts', false, 99, 99),
        read('5', [tool('5', 'Read', 'x.ts')]),
      ]),
      (files: 2, added: 15, removed: 1),
    );
  });

  group('會話的狀態', () {
    final now = DateTime(2026, 10, 16, 9, 0).millisecondsSinceEpoch;

    test('剛改的設定優先，再來是一小時內的 statusLine，最後是對話紀錄', () {
      final status = CliStatus(model: 'claude-opus-5', effort: 'medium', permissionMode: 'default');
      final line = {
        'at': now - 60000,
        'model': {'display_name': 'Opus 5 (1M context)'},
        'fast_mode': true,
      };
      String modeName(String mode) => cliOf('claude')!.modeLabel(mode);
      expect(cliSettings(line, status, now: now, modeName: modeName), (
        model: 'Opus 5 · 1M',
        effort: 'medium',
        fast: true,
        mode: 'Manual',
      ));
      expect(
        cliSettings(
          {...line, 'at': now - 7200000},
          status,
          overrides: const OptionOverride(effort: 'max'),
          now: now,
          modeName: modeName,
        ),
        (model: 'Opus 5', effort: 'max', fast: false, mode: 'Manual'),
      );
      expect(cliSettings(null, null, now: now), (model: null, effort: null, fast: false, mode: null));
    });

    test('即時狀態列的正規化權限模式優先於紀錄，過期時退回紀錄，剛切的設定優先', () {
      final status = CliStatus(permissionMode: 'plan');
      final line = {'at': now - 60000, 'permission_mode': 'manual'};
      expect(cliSettings(line, status, now: now).mode, 'manual');
      expect(cliSettings({...line, 'at': now - 7200000}, status, now: now).mode, 'plan');
      expect(
        cliSettings(
          line,
          status,
          overrides: const OptionOverride(mode: 'auto'),
          now: now,
        ).mode,
        'auto',
      );
      expect(cliSettings({'at': now, 'permission_mode': ''}, status, now: now).mode, 'plan');
    });

    test('剛改的模型、審批模式（選單上的名稱）與剛切的快速模式也優先，跟輸入卡的膠囊一致', () {
      final status = CliStatus(model: 'claude-opus-5', effort: 'medium', permissionMode: 'default', speed: 'standard');
      expect(
        cliSettings(
          null,
          status,
          overrides: const OptionOverride(model: 'Sonnet 5', mode: 'acceptEdits', fast: true),
          now: now,
          modeName: (mode) => cliOf('claude')!.modeLabel(mode),
        ),
        (model: 'Sonnet 5', effort: 'medium', fast: true, mode: 'Accept edits'),
      );
      expect(
        cliSettings(
          null,
          status,
          overrides: const OptionOverride(modeText: 'Auto-review'),
          now: now,
        ).mode,
        'Auto-review',
      );
      // 剛關掉快速模式：一小時內的 statusLine 還寫著快速（Codex 要到下一輪才寫進紀錄），照剛切的寫。
      final line = {'at': now - 60000, 'fast_mode': true};
      expect(cliSettings(line, status, overrides: const OptionOverride(fast: false), now: now).fast, false);
      // 沒切過：照 statusLine，再來是紀錄。
      expect(cliSettings(line, status, now: now).fast, true);
      expect(
        cliSettings(
          null,
          CliStatus(model: 'claude-opus-5', effort: 'medium', permissionMode: 'default', speed: 'fast'),
          now: now,
        ).fast,
        true,
      );
    });
    Session session(Map<String, Object?> patch) => Session.fromJson({
      'id': 's',
      'projectId': 'p',
      'title': 'tap-code · Claude Code',
      'agent': 'claude',
      'executable': 'claude',
      'args': <String>[],
      'createdAt': now - 3600000,
      'status': 'running',
      ...patch,
    });

    test('工作中、等你、空闲、已结束各有自己的狀態點與文字', () {
      expect(
        headStatus(
          session({
            'cli': {'state': 'busy', 'since': now - 180000},
          }),
          now,
        ),
        (glyph: SessionState.running, text: '工作中 · 3 分钟', tone: 'busy'),
      );
      final waiting = headStatus(
        session({
          'cli': {'state': 'waiting', 'since': now},
        }),
        now,
      );
      expect((waiting.glyph, waiting.text), (SessionState.attention, '等你回应'));
      expect(
        headStatus(
          session({
            'cli': {'state': 'idle', 'since': now},
          }),
          now,
        ).text,
        '空闲',
      );
      expect(headStatus(session({'status': 'exited', 'exitCode': 1}), now), (
        glyph: SessionState.exited,
        text: '已结束 · 退出码 1',
        tone: 'ended',
      ));
    });

    test('路徑從前面一段一段省略', () {
      expect(pathCandidates('/srv/shots/demo-app/'), ['/srv/shots/demo-app', '…/shots/demo-app', '…/demo-app']);
      expect(pathCandidates('/'), ['/']);
    });

    test('長的 ID 只留前 8 個字', () {
      expect(shortId('bd8a223c-c2cf-4884'), 'bd8a223c…');
      expect(shortId('short'), 'short');
    });

    test('過去的時刻：今天、昨天寫字，再早寫月/日', () {
      final today = DateTime(2026, 10, 16, 9, 0).millisecondsSinceEpoch;
      expect(dayTime(DateTime(2026, 10, 16, 8, 5).millisecondsSinceEpoch, today), '今天 08:05');
      expect(dayTime(DateTime(2026, 10, 15, 22, 50).millisecondsSinceEpoch, today), '昨天 22:50');
      expect(dayTime(DateTime(2026, 10, 12, 7, 0).millisecondsSinceEpoch, today), '10/12 07:00');
    });
  });
}

// ── 搬自 details.test.ts 的「用量与上下文」：turnSeries、summarizeTurns、刻度、barLayout、組成、上下文與額度、活動統計、
// splitUnits、resetShort、turnClock、花費的組成與按模型。 ──

Item _user(String key, [int? at, String? text]) => UserItem(key: key, text: text ?? key, at: at);
Item _steer(String key, [int? at]) => UserItem(key: key, text: key, at: at, queued: true);
Item _say(String key, [int? at]) => AssistantItem(key: key, text: key, at: at);
Item _steps(String key, int at, [int? resultAt]) => StepsItem(
  key: key,
  at: at,
  steps: [
    ToolStep(
      key: '$key.1',
      at: at,
      id: key,
      name: 'Bash',
      summary: 'npm test',
      result: resultAt == null ? null : ResultEvent(uuid: key, at: resultAt, id: key, ok: true),
    ),
  ],
);
Item _turn(String key, int ms, [double? cost, int? at]) => TurnItem(key: key, ms: ms, cost: cost, at: at);

UsageModel _model(Map<String, dynamic> json) => UsageModel.fromJson(json);

void usageMain() {
  group('turnSeries', () {
    test('有收尾列：用時與花費取自收尾列，跳轉用提問的 key，讀出列用提問的第一行', () {
      expect(
        turnSeries([
          _user('q1', 1000, '修好登录页\n顺便跑测试'),
          _steps('s1', 2000, 3000),
          _say('a1', 4000),
          _turn('t1', 83000, 0.42, 5000),
          _user('q2', 9000),
          _say('a2', 10000),
          _turn('t2', 1000, null, 11000),
        ]),
        [
          const TurnPoint(key: 'q1', prompt: '修好登录页', at: 1000, ms: 83000, cost: 0.42),
          const TurnPoint(key: 'q2', prompt: 'q2', at: 9000, ms: 1000),
        ],
      );
    });

    test('沒有收尾列（SDK 跑的對話）：從提問算到這一輪最後的內容，工具結果的時刻也算', () {
      expect(
        turnSeries([
          _user('q1', 1000),
          _steps('s1', 2000, 7000),
          _user('sdk', 7500),
          _steps('s2', 8000, 12000),
          _say('a1', 9000),
          _user('q2', 20000),
          _say('a2', 26000),
        ]),
        [
          const TurnPoint(key: 'q1', prompt: 'q1', at: 1000, ms: 11000),
          const TurnPoint(key: 'q2', prompt: 'q2', at: 20000, ms: 6000),
        ],
      );
    });

    test('工作中插入的訊息算在這一輪裡；收尾列之後的訊息一定是新的一輪', () {
      final points = turnSeries([
        _user('q1', 1000),
        _steps('s1', 2000, 3000),
        _steer('steer', 3500),
        _steps('s2', 4000, 5000),
        _turn('t1', 6000, 0.1, 7000),
        _user('q2', 8000),
        _say('a2', 9000),
      ]);
      expect(points.map((point) => point.key), ['q1', 'q2']);
      expect(points[0].ms, 6000);
    });

    test('一輪結束後才出現的通知不算進用時；斜杠命令不算一輪', () {
      expect(
        turnSeries([
          _user('q1', 1000),
          _say('a1', 3000),
          NoticeItem(key: 'n', at: 60000, text: '后台任务完成'),
          CommandItem(key: 'c', at: 61000, name: '/model'),
          OutputItem(key: 'o', at: 61500, text: 'Set model to Opus'),
          _user('q2', 70000),
          _say('a2', 71000),
        ]),
        [
          const TurnPoint(key: 'q1', prompt: 'q1', at: 1000, ms: 2000),
          const TurnPoint(key: 'q2', prompt: 'q2', at: 70000, ms: 1000),
        ],
      );
    });

    test('頁首落在一輪中間：有收尾列才算，用收尾列的 key 跳過去', () {
      expect(turnSeries([_steps('s0', 1000, 2000), _say('a0', 3000), _turn('t0', 50000, 0.3, 4000)]), [
        const TurnPoint(key: 't0', at: 4000, ms: 50000, cost: 0.3),
      ]);
      expect(turnSeries([_steps('s0', 1000, 2000), _say('a0', 3000)]), isEmpty);
    });

    test('CLI 正在工作：還沒有收尾列的最後一輪標成進行中', () {
      final items = [_user('q1', 1000), _say('a1', 2000), _turn('t1', 1000), _user('q2', 5000)];
      expect(turnSeries(items, working: true).map((point) => point.live), [false, true]);
      expect(turnSeries(items).any((point) => point.live), isFalse);
      expect(turnSeries(items.sublist(0, 3), working: true).any((point) => point.live), isFalse);
    });

    test('只有圖片的提問寫「图片」，太長的第一行截斷', () {
      final [image, long] = turnSeries([UserItem(key: 'img', text: '', images: 2, at: 1), _user('long', 2, 'x' * 200)]);
      expect(image.prompt, '图片');
      expect(long.prompt, hasLength(121));
    });
  });

  group('summarizeTurns', () {
    test('平均用時只算做完的，累計含還在做的那一輪；花費只算帶得出來的', () {
      expect(
        summarizeTurns(const [
          TurnPoint(key: 'a', ms: 60000, cost: 0.5),
          TurnPoint(key: 'b', ms: 30000),
          TurnPoint(key: 'c'),
          TurnPoint(key: 'd', ms: 999000, live: true),
        ]),
        (count: 4, timed: 2, totalMs: 90000, longestMs: 60000, spentMs: 1089000, priced: 1, totalCost: 0.5),
      );
    });

    test('指紋只在用時、花費或進行中變了時改變', () {
      const base = [TurnPoint(key: 'a', ms: 1000, cost: 0.1)];
      expect(turnsSignature(base), turnsSignature(const [TurnPoint(key: 'a', ms: 1000, cost: 0.1, prompt: '另一份物件')]));
      expect(turnsSignature(base), isNot(turnsSignature(const [TurnPoint(key: 'a', ms: 2000, cost: 0.1)])));
      expect(turnsSignature(base), isNot(turnsSignature(const [TurnPoint(key: 'a', ms: 1000, cost: 0.1, live: true)])));
    });
  });

  group('刻度', () {
    test('用時的上限取一半也是整數單位的時長', () {
      expect(durationCeiling(0), 10000);
      expect(durationCeiling(41000), 60000);
      expect(durationCeiling(83000), 120000);
      expect(durationCeiling(5 * 60000), 6 * 60000);
      expect(durationCeiling(30 * 3600000), 2 * 86400000);
      expect(durationTick(60000), '1m');
      expect(durationTick(30000), '30s');
      expect(durationTick(180000), '3m');
      expect(durationTick(7200000), '2h');
    });

    test('金額刻度不補零', () {
      expect(costTick(0), r'$0');
      expect(costTick(0.25), r'$0.25');
      expect(costTick(2.5), r'$2.5');
      expect(costTick(0.025), r'$0.025');
      expect(costTick(1250), r'$1,250');
    });
  });

  group('barLayout', () {
    test('每一輪一格、長條置中且寬度有上限，很小的值至少看得到，沒有值的不畫', () {
      final (:slot, :bars) = barLayout([1, null, 0.001, 0.5], 200, 100, 1);
      expect(slot, 50);
      expect(bars.map((bar) => bar.index), [0, 2, 3]);
      expect(bars[0], (index: 0, x: 16.0, y: 0.0, width: 18.0, height: 100.0));
      expect(bars[1].height, 2);
      expect((bars[2].y, bars[2].height), (50, 50));
    });

    test('格子很窄時長條之間仍留縫', () {
      final bars = barLayout([1, 1, 1], 24, 10, 1, gap: 2).bars;
      expect(bars.map((bar) => bar.width), [6, 6, 6]);
      expect(bars[1].x - (bars[0].x + bars[0].width), 2);
    });

    test('沒有寬度或上限時不畫', () {
      expect(barLayout([1], 0, 100, 1).bars, isEmpty);
      expect(barLayout([1], 100, 100, 0).bars, isEmpty);
    });
  });

  group('token 組成', () {
    test('依輸入、快取讀取、快取寫入、輸出排，是 0 的不列', () {
      expect(
        compositionParts(const UsageTokens(input: 10, output: 30, cacheRead: 60))
            .map((part) => '${part.key}:${part.share}'),
        ['input:0.1', 'cacheRead:0.6', 'output:0.3'],
      );
      expect(compositionParts(const UsageTokens()), isEmpty);
    });

    test('快取命中率只看輸入這一側', () {
      expect(cacheHitRate(const UsageTokens(input: 10, cacheRead: 80, cacheWrite: 10)), 0.8);
      expect(cacheHitRate(const UsageTokens()), isNull);
    });

    test('區段之間留縫、很小的區段至少 min 寬，合起來剛好是整條', () {
      final segments = stackSegments(
        [
          (key: 'input', value: 1),
          (key: 'cacheRead', value: 9000),
          (key: 'cacheWrite', value: 0),
          (key: 'output', value: 999),
        ],
        100,
        gap: 2,
        min: 3,
      );
      expect(segments.map((segment) => segment.key), ['input', 'cacheRead', 'output']);
      expect(segments[0], (key: 'input', x: 0.0, width: 3.0));
      expect(segments[1].x, 5);
      final last = segments[2];
      expect(last.x + last.width, closeTo(100, 1e-9));
      expect(segments[1].width / last.width, closeTo(9000 / 999, 1e-9));
    });

    test('太窄放不下最小寬度時全部照比例', () {
      final segments = stackSegments([(key: 'a', value: 1), (key: 'b', value: 3)], 6, gap: 2, min: 3);
      expect(segments.map((segment) => segment.width), [1, 3]);
    });
  });

  group('上下文與額度', () {
    test('上下文在前寫用了多少，額度寫重置時刻', () {
      final now = DateTime(2026, 10, 16, 9).millisecondsSinceEpoch;
      final meters = meterList(const ContextDetail(percent: 45, tokens: 90000, window: 200000), [
        Limit(kind: 'five_hour', usedPercent: 41.6, resetsAt: now ~/ 1000 + 9000),
        const Limit(kind: 'seven_day', usedPercent: 83),
      ], now);
      expect(meters.map((meter) => (meter.label, meter.percent, meter.note)), [
        ('上下文', 45, '90k / 200k'),
        ('5 小时', 42, '今天 11:30 重置'),
        ('本周', 83, null),
      ]);
      expect(meters[1].title, '5 小时额度已用 42%，2 小时 30 分后重置');
      expect(meterList(null, const [], now), isEmpty);
    });
  });

  group('活動統計', () {
    Item tool(String key, String name) => StepsItem(
      key: key,
      steps: [ToolStep(key: key, id: key, name: name, summary: '')],
    );

    test('同類的工具合在一起、由多到少；查看輸出與停止不算', () {
      final items = [
        tool('1', 'Bash'),
        tool('2', 'Bash'),
        tool('3', 'BashOutput'),
        tool('4', 'Read'),
        tool('5', 'Grep'),
        tool('6', 'Glob'),
        tool('7', 'Write'),
        tool('8', 'mcp__docs__read'),
      ];
      expect(toolStats(items).map((stat) => '${stat.label}${stat.count}'), ['搜索2', '运行2', 'MCP1', '编辑1', '读取1']);
    });

    test('種類太多時最後一列是「其他」', () {
      final names = ['Bash', 'Read', 'Edit', 'Grep', 'WebFetch', 'Agent', 'Skill', 'LSP'];
      final stats = toolStats([for (final (index, name) in names.indexed) tool('$index', name)]);
      expect(stats, hasLength(6));
      expect(stats[5], (key: 'other', label: '其他', count: 3));
    });
  });

  test('splitUnits：數字與單位分開，空白照留', () {
    String show(String text) => splitUnits(text).map((part) => part.unit ? '[${part.text}]' : part.text).join();
    expect(show(r'$12.34'), r'[$]12.34');
    expect(show(r'<$0.01'), r'[<$]0.01');
    expect(show('4.56M'), '4.56[M]');
    expect(show('1m 23s'), '1[m] 23[s]');
    expect(show('48+'), '48[+]');
    expect(show(r'$1,234'), r'[$]1,234');
  });

  test('resetShort：今天、明天、一週內寫星期幾，再遠才寫月/日', () {
    final now = DateTime(2026, 10, 16, 9).millisecondsSinceEpoch;
    int at(int day, int hour) => DateTime(2026, 10, day, hour, 5).millisecondsSinceEpoch ~/ 1000;
    expect(resetShort(at(16, 14), now), '今天 14:05');
    expect(resetShort(at(17, 3), now), '明天 03:05');
    expect(resetShort(at(19, 3), now), '周一 03:05');
    expect(resetShort(at(23, 3), now), '10/23 03:05');
  });

  test('turnClock：今天只寫時刻，其他日子加上月/日', () {
    final now = DateTime(2026, 10, 16, 18).millisecondsSinceEpoch;
    expect(turnClock(DateTime(2026, 10, 16, 9, 5).millisecondsSinceEpoch, now), '09:05');
    expect(turnClock(DateTime(2026, 10, 15, 23, 59).millisecondsSinceEpoch, now), '10/15 23:59');
  });

  group('花費的組成與按模型', () {
    final json = [
      {
        'agent': 'claude',
        'model': 'claude-haiku-4-5',
        'input': 10,
        'output': 5,
        'cacheRead': 100,
        'cacheWrite': 0,
        'messages': 7,
        'costUsd': 0.1,
        'costs': {'input': 0.01, 'output': 0.05, 'cacheRead': 0.04, 'cacheWrite': 0},
      },
      {
        'agent': 'claude',
        'model': 'claude-opus-5',
        'input': 20,
        'output': 50,
        'cacheRead': 9000,
        'cacheWrite': 300,
        'messages': 91,
        'costUsd': 6.6,
        'costs': {'input': 0.1, 'output': 2.2, 'cacheRead': 3.2, 'cacheWrite': 1.1},
      },
    ];
    final models = [for (final item in json) _model(item)];

    test('依類別加總各模型的花費並算出比例', () {
      final parts = costParts(models.map((model) => model.costs));
      expect(parts.map((part) => part.key), ['input', 'cacheRead', 'cacheWrite', 'output']);
      expect(parts.firstWhere((part) => part.key == 'output').value, closeTo(2.25, 1e-9));
      expect(parts.fold(0.0, (sum, part) => sum + part.share), closeTo(1, 1e-9));
      expect(costParts([null]), isEmpty);
    });

    test('按模型由花費多到少；都沒有價格時改用 token 排', () {
      final rows = modelShares(models);
      expect(rows.map((row) => row.model), ['claude-opus-5', 'claude-haiku-4-5']);
      expect(rows[0].share, closeTo(6.6 / 6.7, 1e-9));
      final unpriced = modelShares([
        for (final item in json) _model({...item}..remove('costUsd')),
      ]);
      expect(unpriced[0].model, 'claude-opus-5');
      expect(unpriced[0].cost, isNull);
    });
  });
}
