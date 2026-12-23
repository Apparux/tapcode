// 搬自 web/src/parserReport.test.ts：同一批案例、同樣的預期值。資料寫成 `GET /agents/<id>/parser` 的 JSON（網頁端的 ParserInfo），
// 時刻用本地時間建構，在任何時區跑都一樣。另加一案：樣本裡整數的浮點數照 JavaScript 寫成整數。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/parser_report.dart';

// 體檢結果範例（Claude Code 外掛 v5）：兩種未識別，已安裝的 2.1.321 比已核對的新。
final at = DateTime(2026, 11, 10, 3, 4).millisecondsSinceEpoch;
final now = DateTime(2026, 11, 10, 3, 5).millisecondsSinceEpoch;

Map<String, dynamic> get census => {
  'at': at,
  'files': 38,
  'partial': 3,
  'bytes': 106159461,
  'lines': 22162,
  'broken': 0,
  'left': 0,
  'kinds': [
    {
      'name': 'fork-context-ref',
      'state': 'unknown',
      'lines': 1,
      'versions': <String>[],
      'sample': {'agentId': '…（17 字）', 'contextLength': 549, 'type': 'fork-context-ref'},
    },
    {
      'name': 'tools-used',
      'state': 'unknown',
      'lines': 1,
      'versions': ['2.1.310'],
      'sample': {
        'tools': ['…（5 字）', '… 共 13 项'],
        'type': 'tools-used',
      },
    },
    {
      'name': 'assistant',
      'state': 'read',
      'lines': 9000,
      'versions': ['2.1.308', '2.1.321'],
    },
    {
      'name': 'progress',
      'state': 'skipped',
      'lines': 40,
      'versions': ['2.1.310'],
    },
  ],
  'versions': [
    {'version': '2.1.321', 'files': 1, 'lines': 2113},
    {'version': '2.1.310', 'files': 20, 'lines': 14262},
    {'version': '2.1.308', 'files': 19, 'lines': 5736},
  ],
};

Map<String, dynamic> get info => {
  'version': 5,
  'checked': '2.1.310',
  'builtin': '2.1.310',
  'verified': null,
  'abilities': <Object>[],
  'changes': <Object>[],
  'records': {
    'roots': ['/root/.claude/projects'],
    'files': 38,
    'bytes': 106159461,
  },
  'census': census,
  'source': 'server/src/harness/claude',
};

const ReportServer server = (version: '0.3.0-preview.501', os: 'linux', arch: 'x86_64');

void main() {
  test('報告裡的時刻寫到分鐘', () {
    expect(reportTime(DateTime(2026, 1, 2, 9, 7).millisecondsSinceEpoch), '2026-01-02 09:07');
  });

  test('問題：未識別的種類一種一項（附樣本），已安裝的版本比已核對的新時另一項', () {
    final problems = parserProblems(info, '2.1.321', true);
    expect(problems.map((problem) => problem.title), [
      '未识别的种类：`fork-context-ref`',
      '未识别的种类：`tools-used`',
      '已安装版本尚未核对：2.1.321',
    ]);
    expect(problems[0].facts, ['行数：1', '写入的 CLI 版本：无法判断']);
    expect(problems[1].facts, ['行数：1', '写入的 CLI 版本：2.1.310']);
    expect(problems[1].sample, (census['kinds'] as List)[1]['sample']);
    expect(problems[2].facts, ['已核对至：2.1.310（内置）', '2.1.321 写入的记录：1 份，2113 行', '其中未识别的种类：无']);
    // 已安裝的就是已核對的（或更舊）：只有未識別的種類。
    expect(parserProblems(info, '2.1.310', false), hasLength(2));
    // 尚未體檢：沒有可報的。
    expect(parserProblems({...info, 'census': null}, '2.1.321', true), isEmpty);
  });

  test('已安裝的版本寫入的紀錄裡有未識別的種類、或還沒有那一版的紀錄', () {
    final fresh = parserProblems(info, '2.1.310', true).last;
    expect(fresh.facts.last, '其中未识别的种类：tools-used');
    final none = parserProblems(info, '2.1.330', true).last;
    expect(none.facts, ['已核对至：2.1.310（内置）', '2.1.330 写入的记录：无（扫描范围内尚无该版本写入的记录）']);
    // 本機核對過的寫「本机核对」。
    final verified = {
      ...info,
      'checked': '2.1.312',
      'verified': {'version': '2.1.312', 'at': at},
    };
    expect(parserProblems(verified, '2.1.321', true).last.facts[0], '已核对至：2.1.312（本机核对）');
  });

  test('固定格式：標題、格式與時間，接著环境、体检、问题，有問題時最後是处理方式', () {
    final report = parserReport(
      agent: 'claude',
      info: info,
      installed: '2.1.321',
      newer: true,
      server: server,
      now: now,
    );
    expect(
      report,
      [
        '# 对话解析问题报告：Claude Code',
        '',
        '- 格式：$reportFormat',
        '- 生成时间：2026-11-10 03:05',
        '',
        '## 环境',
        '',
        '- CLI：Claude Code（claude），已安装 2.1.321',
        '- 对话解析：外挂 v5，已核对至 2.1.310（内置），源码 server/src/harness/claude/',
        '- Tap-Code：0.3.0-preview.501',
        '- 执行机器：Linux · x86_64',
        '',
        '## 体检',
        '',
        '- 时间：2026-11-10 03:04',
        '- 范围：38 份记录，22162 行（3 份过大，只读取文件尾；0 份超出上限，未扫描）',
        '- 无法解析：0 行',
        '- 各版本写入：2.1.321 1 份 2113 行；2.1.310 20 份 14262 行；2.1.308 19 份 5736 行',
        '- 种类：未识别 2，已读取 1，已略过 1',
        '',
        '## 问题（3）',
        '',
        '### 1. 未识别的种类：`fork-context-ref`',
        '',
        '- 行数：1',
        '- 写入的 CLI 版本：无法判断',
        '- 样本（已去除内容，字符串只保留长度）：',
        '',
        '```json',
        '{',
        '  "agentId": "…（17 字）",',
        '  "contextLength": 549,',
        '  "type": "fork-context-ref"',
        '}',
        '```',
        '',
        '### 2. 未识别的种类：`tools-used`',
        '',
        '- 行数：1',
        '- 写入的 CLI 版本：2.1.310',
        '- 样本（已去除内容，字符串只保留长度）：',
        '',
        '```json',
        '{',
        '  "tools": [',
        '    "…（5 字）",',
        '    "… 共 13 项"',
        '  ],',
        '  "type": "tools-used"',
        '}',
        '```',
        '',
        '### 3. 已安装版本尚未核对：2.1.321',
        '',
        '- 已核对至：2.1.310（内置）',
        '- 2.1.321 写入的记录：1 份，2113 行',
        '- 其中未识别的种类：无',
        '',
        '## 处理方式',
        '',
        '按 `server/src/harness/AGENTS.md` 的「CLI 改版、纪录写法改变时」修改 `server/src/harness/claude/`：',
        '',
        '- 未识别的种类：已接入解析的加入 `census.rs` 的 read；确认无需显示的加入 skipped，并注明原因。',
        '- 读取方式改变时：外挂版本加一，并补上更新记录。',
        '- 以新版 CLI 写入的记录核对后：更新已核对版本。',
        '',
      ].join('\n'),
    );
  });

  test('沒有問題時寫「未发现问题」，不寫处理方式；讀不到的環境寫未知', () {
    final clean = {
      ...info,
      'census': {
        ...census,
        'kinds': [
          for (final kind in census['kinds'] as List)
            if ((kind as Map)['state'] != 'unknown') kind,
        ],
      },
    };
    final report = parserReport(agent: 'codex', info: clean, now: now);
    expect(report, contains('# 对话解析问题报告：Codex'));
    expect(report, contains('- CLI：Codex（codex），已安装 未知'));
    expect(report, contains('- Tap-Code：未标版本号'));
    expect(report, contains('- 执行机器：未知'));
    expect(report, contains('## 问题（0）\n\n未发现问题。\n'));
    expect(report, isNot(contains('## 处理方式')));
    // 不帶紀錄的位置（可以公開貼上）。
    expect(report, isNot(contains('/root/.claude')));
  });

  test('尚未體檢：只寫环境與「尚未体检」', () {
    final report = parserReport(agent: 'claude', info: {...info, 'census': null}, now: now);
    expect(report.endsWith('## 体检\n\n尚未体检。\n'), isTrue);
    expect(report, isNot(contains('## 问题')));
  });

  test('樣本照 JSON.stringify(sample, null, 2) 寫：整數的浮點數不帶「.0」，空的清單與物件寫在一行', () {
    expect(
      sampleText({'count': 3.0, 'ratio': 0.5, 'list': <Object>[], 'map': <String, Object>{}}),
      ['{', '  "count": 3,', '  "ratio": 0.5,', '  "list": [],', '  "map": {}', '}'].join('\n'),
    );
    expect(sampleText(null), 'null');
  });
}
