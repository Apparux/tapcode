// 對話解析的問題報告（web/src/parserReport.ts，逐行搬的；測試在 test/logic/parser_report_test.dart，網頁端的案例一起搬過來）：
// 把體檢的結果整理成固定格式的 Markdown，在設定「对话解析」某個 CLI 的那一頁複製，供開發者
// 維護外掛。段落與每一行的欄位固定，格式改了要把 [reportFormat] 的版本號加一（跟網頁端一起改）。只有已去除內容的樣本（字串
// 只剩長度），不含紀錄的路徑與內容，可以直接貼到公開的地方。
//
// 資料是 `GET /agents/<id>/parser` 原樣的 JSON（網頁端 parserApi.ts 的 ParserInfo），種類有沒有樣本照有沒有 `sample` 這個鍵算
// （網頁端的 `kind.sample !== undefined`）。
import 'dart:convert';

import 'agent_kinds.dart' show agentNameOf;
import 'format.dart' show hourMinute;
import 'servers.dart' show systemText;

/// 報告格式的名稱與版本號（寫在報告開頭）。
const reportFormat = 'tap-code-parser-report/1';

/// 一個要交給開發者處理的問題：標題、一行一項的事實，未識別的種類另附樣本。
class ParserProblem {
  const ParserProblem({required this.title, required this.facts, this.sample, this.sampled = false});

  final String title;
  final List<String> facts;

  /// 已去除內容的樣本（[sampled] 是 true 時才有；樣本本身可以是 null）。
  final Object? sample;
  final bool sampled;
}

/// 執行機器：Tap-Code 的版本、系統與架構（`/info`）。
typedef ReportServer = ({String? version, String? os, String? arch});

Map<String, dynamic>? _map(Object? value) => value is Map ? value.cast<String, dynamic>() : null;

List<Map<String, dynamic>> _maps(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is Map) item.cast<String, dynamic>(),
];

List<String> _strings(Object? value) => [
  if (value is List)
    for (final item in value) '$item',
];

/// 數字照 JavaScript 寫：整數的浮點數不帶「.0」。
String _number(Object? value) =>
    value is double && value == value.truncateToDouble() && value.isFinite ? value.toInt().toString() : '$value';

/// 體檢裡未識別的種類（照後端給的順序）。
List<Map<String, dynamic>> unknownKinds(Map<String, dynamic>? census) =>
    _maps(census?['kinds']).where((kind) => kind['state'] == 'unknown').toList();

/// 報告裡的時刻，格式為 `YYYY-MM-DD HH:mm`（執行報告這台裝置的時區）。
String reportTime(int at) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  String pad(int value) => '$value'.padLeft(2, '0');
  return '${date.year}-${pad(date.month)}-${pad(date.day)} ${hourMinute(at)}';
}

/// 已核對至哪一版與它的來源：「2.1.310（内置）」「2.1.321（本机核对）」。
String _checkedText(Map<String, dynamic> info) {
  final local = _map(info['verified'])?['version'] == info['checked'];
  return '${info['checked']}（${local ? '本机核对' : '内置'}）';
}

/// 樣本寫成 JSON（兩格縮排，跟 JavaScript 的 `JSON.stringify(sample, null, 2)` 一樣：整數的浮點數不帶「.0」）。
String sampleText(Object? sample) => const JsonEncoder.withIndent('  ').convert(_plain(sample));

Object? _plain(Object? value) => switch (value) {
  double() when value.isFinite && value == value.truncateToDouble() && value.abs() < 9007199254740992 => value.toInt(),
  Map() => {for (final MapEntry(key: name, value: item) in value.entries) '$name': _plain(item)},
  List() => [for (final item in value) _plain(item)],
  _ => value,
};

/// 體檢結果裡要交給開發者處理的問題：未識別的種類（行數多的在前，附樣本），以及已安裝的版本比已核對的新（寫出那一版寫入的
/// 紀錄裡有沒有未識別的種類）。尚未體檢時沒有。
List<ParserProblem> parserProblems(Map<String, dynamic> info, [String? installed, bool newer = false]) {
  final census = _map(info['census']);
  if (census == null) return const [];
  final unknown = unknownKinds(census);
  final problems = [
    for (final kind in unknown)
      ParserProblem(
        title: '未识别的种类：`${kind['name']}`',
        facts: [
          '行数：${_number(kind['lines'])}',
          '写入的 CLI 版本：${_strings(kind['versions']).isNotEmpty ? _strings(kind['versions']).join('、') : '无法判断'}',
        ],
        sample: kind['sample'],
        sampled: kind.containsKey('sample'),
      ),
  ];
  if (installed != null && installed.isNotEmpty && newer) {
    final written = _maps(census['versions']).where((item) => item['version'] == installed).firstOrNull;
    final names = [
      for (final kind in unknown)
        if (_strings(kind['versions']).contains(installed)) '${kind['name']}',
    ];
    problems.add(
      ParserProblem(
        title: '已安装版本尚未核对：$installed',
        facts: [
          '已核对至：${_checkedText(info)}',
          written != null
              ? '$installed 写入的记录：${_number(written['files'])} 份，${_number(written['lines'])} 行'
              : '$installed 写入的记录：无（扫描范围内尚无该版本写入的记录）',
          if (written != null) '其中未识别的种类：${names.isNotEmpty ? names.join('、') : '无'}',
        ],
      ),
    );
  }
  return problems;
}

/// 固定格式的問題報告（Markdown）：標題、格式與生成時間，接著「环境」「体检」「问题（N）」三段，有問題時最後是「处理方式」。
/// 每段的行與欄位順序固定；問題一個一節，標題編號，事實一行一項，樣本放在 json 程式碼區塊裡。
String parserReport({
  required String agent,
  required Map<String, dynamic> info,
  String? installed,
  bool newer = false,
  ReportServer? server,
  required int now,
}) {
  final census = _map(info['census']);
  final name = agentNameOf(agent);
  final version = server?.version;
  final lines = <String>[
    '# 对话解析问题报告：$name',
    '',
    '- 格式：$reportFormat',
    '- 生成时间：${reportTime(now)}',
    '',
    '## 环境',
    '',
    '- CLI：$name（$agent），已安装 ${installed != null && installed.isNotEmpty ? installed : '未知'}',
    '- 对话解析：外挂 v${_number(info['version'])}，已核对至 ${_checkedText(info)}，源码 ${info['source']}/',
    '- Tap-Code：${version != null && version.isNotEmpty ? version : '未标版本号'}',
    '- 执行机器：${systemText(server?.os, server?.arch) ?? '未知'}',
    '',
    '## 体检',
    '',
  ];
  if (census == null) {
    lines.add('尚未体检。');
    return '${lines.join('\n')}\n';
  }
  final kinds = _maps(census['kinds']);
  int count(String state) => kinds.where((kind) => kind['state'] == state).length;
  final versions = _maps(census['versions']);
  lines.addAll([
    '- 时间：${reportTime((census['at'] as num? ?? 0).toInt())}',
    '- 范围：${_number(census['files'])} 份记录，${_number(census['lines'])} 行（${_number(census['partial'])} 份过大，只读取文件尾；'
        '${_number(census['left'])} 份超出上限，未扫描）',
    '- 无法解析：${_number(census['broken'])} 行',
    '- 各版本写入：${versions.isNotEmpty ? versions.map((item) => '${item['version']} ${_number(item['files'])} 份 ${_number(item['lines'])} 行').join('；') : '无法判断'}',
    '- 种类：未识别 ${count('unknown')}，已读取 ${count('read')}，已略过 ${count('skipped')}',
    '',
  ]);
  final problems = parserProblems(info, installed, newer);
  lines.addAll(['## 问题（${problems.length}）', '']);
  if (problems.isEmpty) {
    lines.add('未发现问题。');
    return '${lines.join('\n')}\n';
  }
  for (final (index, problem) in problems.indexed) {
    lines.addAll(['### ${index + 1}. ${problem.title}', '']);
    lines.addAll(problem.facts.map((fact) => '- $fact'));
    if (problem.sampled) {
      lines.addAll(['- 样本（已去除内容，字符串只保留长度）：', '', '```json', sampleText(problem.sample), '```']);
    }
    lines.add('');
  }
  lines.addAll([
    '## 处理方式',
    '',
    '按 `server/src/harness/AGENTS.md` 的「CLI 改版、纪录写法改变时」修改 `${info['source']}/`：',
    '',
    '- 未识别的种类：已接入解析的加入 `census.rs` 的 read；确认无需显示的加入 skipped，并注明原因。',
    '- 读取方式改变时：外挂版本加一，并补上更新记录。',
    '- 以新版 CLI 写入的记录核对后：更新已核对版本。',
  ]);
  return '${lines.join('\n')}\n';
}
