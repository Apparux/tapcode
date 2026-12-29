// 對話整理成一輪一輪（你的提問、中途插入的話、回覆、工作過程、收尾），再寫成 Markdown 或獨立的 HTML 檔（「导出对话」），
// 或畫成圖片（「复制为图片」與匯出的圖片，見 lib/pages/session/share_card.dart）。對應 web/src/exportChat.ts，逐行搬過來；
// HTML 檔裡的回覆照 Markdown 畫成 HTML（[toHtml] 的 `markdown`，見 lib/ui/markdown_html.dart）。圖片的卡片用元件畫，
// 沒有搬 turnHtml 的 `card` 那一支。測試在 test/logic/export_chat_test.dart（搬自 web/src/exportChat.test.ts）。
// 內容全部來自 CLI 的紀錄，Tap-Code 不加任何生成的文字。
import 'transcript.dart';
import 'usage.dart' show formatUsd;

/// 圖片最上面那一行：對話標題、CLI 的名稱（Claude Code、Codex）、專案、模型、匯出的時刻（毫秒）。
class ExportMeta {
  const ExportMeta({required this.title, required this.agent, this.project, this.model, required this.exportedAt});

  final String title;
  final String agent;
  final String? project;
  final String? model;
  final int exportedAt;
}

/// 一輪裡的一塊（網頁端 ExportBlock 的 `kind`，一種一個子類別）。
sealed class ExportBlock {}

/// 回覆的文字。[last]：這一輪留在摺疊外面的回答（最後連續的幾則非過程旁白，後面的通知不算；以及途中有份量的說明）；其他是工作
/// 中途說的話。
/// [uuid] 是紀錄那一行，回覆引用的本機圖檔照它向伺服器要。
class ReplyBlock extends ExportBlock {
  ReplyBlock(this.text, {this.uuid, this.phase});

  final String text;
  final String? uuid;
  final String? phase;
  var last = false;
}

/// 工作中插入當前回合的話。
class InsertBlock extends ExportBlock {
  InsertBlock(this.text);

  final String text;
}

/// 連續的工作步驟（思考、工具）。
class StepsBlock extends ExportBlock {
  StepsBlock(this.steps);

  final List<Step> steps;
}

/// 計畫與它的狀態（等你确认、已确认、未采用）。
class PlanBlock extends ExportBlock {
  PlanBlock(this.text, this.state);

  final String text;
  final String state;
}

/// 命令的輸出（`!` 命令、斜杠命令）。
class OutputBlock extends ExportBlock {
  OutputBlock(this.text);

  final String text;
}

/// 通知與錯誤、模型回退、模型自行寫入的訊息（[fabricated]）。
class NoticeBlock extends ExportBlock {
  NoticeBlock(this.text, {required this.error, this.fabricated = false});

  final String text;
  final bool error;
  final bool fabricated;
}

/// 上下文壓縮。
class CompactBlock extends ExportBlock {}

/// 這一輪的開頭：你的提問、斜杠命令或 `!` 命令。[uuid]：紀錄那一行，附的圖片照它向伺服器要。
typedef ExportPrompt = ({String text, int? at, int? images, String? uuid});

/// 收尾：用時、花費、改了幾行。
typedef ExportEnd = ({int? at, int ms, double? cost, int? added, int? removed});

class ExportTurn {
  ExportTurn({this.prompt, List<ExportBlock>? blocks, this.end}) : blocks = blocks ?? [];

  /// 對話開頭還沒有提問的部分沒有。
  final ExportPrompt? prompt;
  final List<ExportBlock> blocks;
  ExportEnd? end;
}

/// 時間線分成一輪一輪：你送出的一句話開始一輪，收尾列結束；中途插入的話留在那一輪裡。
List<ExportTurn> exportTurns(List<Item> items) {
  final inserted = insertedKeys(items);
  final turns = <ExportTurn>[];
  ExportTurn? turn;
  ExportTurn open([ExportPrompt? prompt]) {
    final opened = ExportTurn(prompt: prompt);
    turns.add(opened);
    return turn = opened;
  }

  ExportTurn current() => turn ?? open();
  void addSteps(List<Step> steps) {
    final blocks = current().blocks;
    final last = blocks.isEmpty ? null : blocks.last;
    if (last is StepsBlock) {
      last.steps.addAll(steps);
    } else {
      blocks.add(StepsBlock([...steps]));
    }
  }

  for (final item in items) {
    switch (item) {
      case UserItem():
        if (inserted.contains(item.key)) {
          current().blocks.add(InsertBlock(item.text));
        } else {
          open((text: item.text, at: item.at, images: item.images, uuid: item.uuid));
        }
      case CommandItem(:final name, :final args):
        final tail = args != null && args.isNotEmpty ? '${name == '!' ? '' : ' '}$args' : '';
        open((text: '$name$tail', at: item.at, images: null, uuid: null));
      case AssistantItem():
        if (item.text.trim().isNotEmpty) {
          current().blocks.add(ReplyBlock(item.text, uuid: item.uuid, phase: item.phase));
        }
      case ThoughtItem():
        addSteps([ThinkingStep(key: item.key, at: item.at, text: item.text ?? '', ms: item.ms, title: item.title)]);
      case StepsItem():
        addSteps(item.steps);
      case PlanItem(:final result):
        current().blocks.add(
          PlanBlock(
            item.text,
            result != null
                ? result.ok
                      ? '已确认'
                      : '未采用'
                : '等你确认',
          ),
        );
      case OutputItem():
        current().blocks.add(OutputBlock(item.text));
      case ErrorItem():
        current().blocks.add(NoticeBlock(item.text, error: true));
      case NoticeItem():
        current().blocks.add(NoticeBlock(item.text, error: false));
      case FabricatedItem():
        // 只標示有這一段；原文不是回答，內容也未經證實。
        current().blocks.add(NoticeBlock(fabricatedText(item), error: false, fabricated: true));
      case FallbackItem():
        current().blocks.add(NoticeBlock(fallbackText(item.from, item.to), error: false));
      case CompactItem():
        current().blocks.add(CompactBlock());
      case TurnItem():
        current().end = (at: item.at, ms: item.ms, cost: item.cost, added: item.added, removed: item.removed);
        turn = null;
      case PauseItem() || RecapItem():
        break;
    }
  }
  for (final entry in turns) {
    _markFinal(entry.blocks);
  }
  return [
    for (final entry in turns)
      if (entry.prompt != null || entry.blocks.isNotEmpty) entry,
  ];
}

/// 標出最後的回答：從後面往前，跳過通知，連續的非過程旁白（`phase != 'commentary'`）回覆文字都算
/// （跟對話裡摺起過程的判斷一樣）；途中有份量的說明（[standsAlone]）在對話裡留在外面，匯出成圖片時也算回答。
void _markFinal(List<ExportBlock> blocks) {
  for (final block in blocks) {
    if (block is ReplyBlock && standsAlone(block.text)) block.last = true;
  }
  var at = blocks.length - 1;
  while (at >= 0 && (blocks[at] is NoticeBlock || blocks[at] is CompactBlock)) {
    at -= 1;
  }
  for (; at >= 0; at -= 1) {
    final block = blocks[at];
    // 同一則回覆被模型寫的假訊息隔開：前面那一段也是回答。
    if (block is NoticeBlock && block.fabricated) continue;
    if (block is! ReplyBlock || block.phase == 'commentary') break;
    block.last = true;
  }
}

String _pad(int value) => value.toString().padLeft(2, '0');

/// 完整的日期時刻（這台裝置的時區），格式為 `YYYY-MM-DD HH:mm`。
String stamp(int at) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  return '${date.year}-${_pad(date.month)}-${_pad(date.day)} ${_pad(date.hour)}:${_pad(date.minute)}';
}

final _unsafe = RegExp(r'[\\/:*?"<>|\u0000-\u001f]+');
final _spaces = RegExp(r'\s+');

/// 檔名：對話標題（去掉檔名不能用的字）加上匯出的時刻。標題最多取 60 個 UTF-16 單位（跟網頁端的 slice 一樣）。
String exportName(ExportMeta meta, String extension) {
  final date = DateTime.fromMillisecondsSinceEpoch(meta.exportedAt);
  final time = '${date.year}${_pad(date.month)}${_pad(date.day)}-${_pad(date.hour)}${_pad(date.minute)}';
  var title = meta.title.replaceAll(_unsafe, ' ').replaceAll(_spaces, ' ').trim();
  if (title.length > 60) title = title.substring(0, 60);
  title = title.trim();
  return '${title.isNotEmpty ? title : '对话'}-$time.$extension';
}

/// 標題底下那一行：CLI 與模型、專案、匯出的時刻。
String metaLine(ExportMeta meta) {
  final model = meta.model;
  final project = meta.project;
  return [
    model != null && model.isNotEmpty ? '${meta.agent} · $model' : meta.agent,
    if (project != null && project.isNotEmpty) '项目 $project',
    '导出于 ${stamp(meta.exportedAt)}',
  ].join(' · ');
}

/// 收尾那一行：用時、花費、改了幾行。
String endLine(ExportEnd? end) {
  if (end == null) return '';
  final cost = end.cost;
  final added = end.added ?? 0;
  final removed = end.removed ?? 0;
  return [
    if (end.ms > 0) '用时 ${duration(end.ms)}',
    if (cost != null && cost > 0) formatUsd(cost),
    if (added != 0 || removed != 0) '+$added −$removed',
  ].join(' · ');
}

/// 一步工作的一行說明（不含 Markdown 標記）：工具、摘要、增刪行數、失敗。
({String label, String text, bool code, String note}) stepLine(Step step) {
  switch (step) {
    case ThinkingStep(:final title, :final ms):
      // 思考寫標題（Codex 的思考摘要開頭那一行），沒有時只寫想了多久。
      return (label: '思考', text: title ?? '', code: false, note: ms != null && ms != 0 ? duration(ms) : '');
    case ToolStep(:final result, :final description, :final name, :final summary):
      final added = result?.added ?? 0;
      final removed = result?.removed ?? 0;
      final notes = [
        if (result != null && (added != 0 || removed != 0)) '+$added −$removed',
        if (result != null && !result.ok) '失败',
      ];
      return (
        // CLI 寫了這一步在做什麼就接在動詞後面（跟對話裡、終端裡一樣），命令照舊放在後面。
        label: description != null && description.isNotEmpty ? '${toolLabel(name)} $description' : toolLabel(name),
        text: summary.split('\n').first,
        code: name == 'Bash',
        note: notes.join(' · '),
      );
  }
}

/// 工作過程的摘要（「运行 3 条命令、编辑 2 次文件」）。
String stepsSummary(List<Step> steps) {
  var commands = 0;
  var edits = 0;
  var other = 0;
  var thinking = 0;
  for (final step in steps) {
    if (step is ThinkingStep) {
      thinking += 1;
    } else if (step is ToolStep && step.name == 'Bash') {
      commands += 1;
    } else if (step is ToolStep && editTools.contains(step.name)) {
      edits += 1;
    } else {
      other += 1;
    }
  }
  final parts = [
    if (commands > 0) '运行 $commands 条命令',
    if (edits > 0) '编辑 $edits 次文件',
    if (other > 0) '$other 次其他工具',
    if (thinking > 0) '思考 $thinking 次',
  ];
  return parts.isEmpty ? '工作过程' : parts.join('、');
}

final _backticks = RegExp('`+');

int _longestRun(String text) =>
    _backticks.allMatches(text).fold(0, (most, match) => match.group(0)!.length > most ? match.group(0)!.length : most);

/// 包成行內程式碼：內容有反引號時用更長的一串。
String _inlineCode(String text) {
  final longest = _longestRun(text);
  final fence = '`' * (longest + 1);
  return longest > 0 ? '$fence $text $fence' : '$fence$text$fence';
}

String _fenced(String text, [String language = '']) {
  final longest = _longestRun(text) < 2 ? 2 : _longestRun(text);
  final fence = '`' * (longest + 1);
  return '$fence$language\n${text.replaceAll(RegExp(r'\n+$'), '')}\n$fence';
}

String _quote(String text) => text.split('\n').map((line) => line.isNotEmpty ? '> $line' : '>').join('\n');

/// 整段對話寫成 Markdown：提問是引用，工作過程（[steps]）收在 `<details>` 裡，每一輪最後一行收尾。
String toMarkdown(ExportMeta meta, List<ExportTurn> turns, {required bool steps}) {
  final out = <String>['# ${meta.title}', '', '> ${metaLine(meta)}'];
  var number = 0;
  for (final turn in turns) {
    out.addAll(['', '---', '']);
    final prompt = turn.prompt;
    if (prompt != null) {
      number += 1;
      out.addAll(['## 第 $number 轮${prompt.at != null ? ' · ${stamp(prompt.at!)}' : ''}', '']);
      out.add(_quote(prompt.text));
      if ((prompt.images ?? 0) > 0) out.addAll(['>', '> （附图 ${prompt.images} 张）']);
    }
    for (final block in turn.blocks) {
      switch (block) {
        case ReplyBlock(:final text):
          out.addAll(['', text.trim()]);
        case InsertBlock(:final text):
          out.addAll(['', _quote('**插入当前回合**：$text')]);
        case StepsBlock(steps: final list):
          if (!steps) break;
          out.addAll(['', '<details>', '<summary>${stepsSummary(list)}</summary>', '']);
          for (final step in list) {
            final line = stepLine(step);
            final text = line.text.isNotEmpty ? '：${line.code ? _inlineCode(line.text) : line.text}' : '';
            out.add('- ${line.label}$text${line.note.isNotEmpty ? '（${line.note}）' : ''}');
          }
          out.addAll(['', '</details>']);
        case PlanBlock(:final text, :final state):
          out.addAll(['', '**计划**（$state）', '', text.trim()]);
        case OutputBlock(:final text):
          out.addAll(['', _fenced(text, 'text')]);
        case NoticeBlock(:final text, :final error):
          out.addAll(['', error ? '**出错**：$text' : '*$text*']);
        case CompactBlock():
          out.addAll(['', '*上下文已压缩*']);
      }
    }
    final end = endLine(turn.end);
    if (end.isNotEmpty) out.addAll(['', '*$end*']);
  }
  return '${out.join('\n')}\n';
}

const _entities = {'&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'};

/// 跳脫 HTML 的五個字元。
String escapeHtml(String text) => text.replaceAllMapped(RegExp('[&<>"\']'), (match) => _entities[match.group(0)]!);

/// 一輪的 HTML 片段（匯出的 HTML 檔）：[number] 是第幾輪（有提問的才有），[markdown] 把回覆畫成 HTML。
String turnHtml(ExportTurn turn, {required bool steps, int? number, required String Function(String text) markdown}) {
  final parts = <String>[];
  final prompt = turn.prompt;
  if (prompt != null) {
    if (number != null) {
      parts.add('<h2>第 $number 轮${prompt.at != null ? ' <time>${stamp(prompt.at!)}</time>' : ''}</h2>');
    }
    final images = (prompt.images ?? 0) > 0 ? '<span class="bubble-meta">附图 ${prompt.images} 张</span>' : '';
    parts.add('<div class="chat-user"><div class="bubble">${escapeHtml(prompt.text)}</div>$images</div>');
  }
  for (final block in turn.blocks) {
    switch (block) {
      case ReplyBlock(:final text):
        parts.add('<div class="chat-assistant"><div class="md">${markdown(text)}</div></div>');
      case InsertBlock(:final text):
        parts.add(
          '<div class="chat-user is-queued"><div class="bubble">${escapeHtml(text)}</div><span class="bubble-meta">插入当前回合</span></div>',
        );
      case StepsBlock(steps: final list):
        if (!steps) break;
        final rows = list.map((step) {
          final line = stepLine(step);
          final text = line.text.isNotEmpty
              ? (line.code ? '<code>${escapeHtml(line.text)}</code>' : escapeHtml(line.text))
              : '';
          return '<li><strong>${escapeHtml(line.label)}</strong>${text.isNotEmpty ? ' $text' : ''}${line.note.isNotEmpty ? ' <small>${escapeHtml(line.note)}</small>' : ''}</li>';
        }).join();
        parts.add(
          '<details class="export-steps"><summary>${escapeHtml(stepsSummary(list))}</summary><ul>$rows</ul></details>',
        );
      case PlanBlock(:final text, :final state):
        parts.add(
          '<div class="export-plan"><strong>计划</strong> <small>${escapeHtml(state)}</small><div class="md">${markdown(text)}</div></div>',
        );
      case OutputBlock(:final text):
        parts.add('<pre class="export-output">${escapeHtml(text)}</pre>');
      case NoticeBlock(:final text, :final error):
        parts.add('<p class="export-notice${error ? ' is-error' : ''}">${escapeHtml(text)}</p>');
      case CompactBlock():
        parts.add('<p class="export-notice">上下文已压缩</p>');
    }
  }
  final end = endLine(turn.end);
  if (end.isNotEmpty) parts.add('<p class="export-end">${escapeHtml(end)}</p>');
  return '<section class="export-turn">${parts.join()}</section>';
}

const _htmlStyle = '''
:root{color-scheme:light dark;--bg:#fff;--fg:#18181b;--muted:#71717a;--line:#e4e4e7;--soft:#f4f4f5;--bubble:#f1f1f3;--code:#f4f4f5;--brand:#2563eb}
@media (prefers-color-scheme:dark){:root{--bg:#121214;--fg:#ececee;--muted:#a1a1aa;--line:#2a2a2e;--soft:#1c1c1f;--bubble:#232327;--code:#1c1c1f;--brand:#7aa2ff}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.65 -apple-system,BlinkMacSystemFont,"PingFang SC","Hiragino Sans GB","Microsoft YaHei","Noto Sans CJK SC",sans-serif;-webkit-text-size-adjust:100%}
main{max-width:780px;margin:0 auto;padding:32px 20px 64px}
h1{font-size:24px;line-height:1.3;margin:0 0 6px}
.meta{margin:0 0 8px;color:var(--muted);font-size:13px}
.export-turn{padding:22px 0;border-top:1px solid var(--line)}
h2{font-size:13px;font-weight:600;color:var(--muted);margin:0 0 12px}
h2 time{font-weight:400;margin-left:6px}
.chat-user{display:flex;flex-direction:column;align-items:flex-end;margin:0 0 14px}
.bubble{max-width:86%;padding:9px 14px;border-radius:12px;background:var(--bubble);white-space:pre-wrap;overflow-wrap:anywhere;line-height:1.5}
.bubble-meta{color:var(--muted);font-size:12px;margin-top:4px}
.chat-user.is-queued .bubble-meta{color:var(--brand)}
.chat-assistant{margin:0 0 12px;overflow-wrap:anywhere}
.md>:first-child{margin-top:0}.md>:last-child{margin-bottom:0}
.md p,.md ul,.md ol,.md pre,.md blockquote,.md .md-table{margin:0 0 .8em}
.md h1,.md h2,.md h3,.md h4{font-size:1.05em;margin:1.2em 0 .5em;color:var(--fg)}
.md code{font:0.88em/1.5 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;background:var(--code);border-radius:5px;padding:.1em .35em}
.md pre{background:var(--code);border:1px solid var(--line);border-radius:10px;padding:12px 14px;overflow:auto}
.md pre code{background:none;padding:0;font-size:13px}
.md blockquote{border-left:3px solid var(--line);margin-left:0;padding-left:12px;color:var(--muted)}
.md a{color:var(--brand)}
.md-table{overflow-x:auto}.md table{border-collapse:collapse;font-size:14px}.md th,.md td{border:1px solid var(--line);padding:6px 10px;text-align:left}
.md img{max-width:100%}
.export-steps{margin:0 0 12px;border:1px solid var(--line);border-radius:10px;padding:8px 12px;font-size:13px}
.export-steps summary{cursor:pointer;color:var(--muted)}
.export-steps ul{margin:8px 0 0;padding-left:18px}
.export-steps li{margin:2px 0;overflow-wrap:anywhere}
.export-steps code,.export-output{font:12.5px/1.5 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
.export-steps small{color:var(--muted)}
.export-plan{margin:0 0 12px;padding:10px 14px;border:1px solid var(--line);border-radius:10px}
.export-plan small{color:var(--muted)}
.export-output{background:var(--code);border-radius:10px;padding:12px 14px;white-space:pre-wrap;overflow-wrap:anywhere;margin:0 0 12px}
.export-notice{color:var(--muted);font-size:13px;margin:0 0 12px}
.export-notice.is-error{color:#dc2626}
.export-end{color:var(--muted);font-size:12.5px;margin:4px 0 0}
''';

/// 整段對話寫成獨立的 HTML 檔（樣式寫在檔案裡，跟著系統的深淺色）。
String toHtml(
  ExportMeta meta,
  List<ExportTurn> turns, {
  required bool steps,
  required String Function(String text) markdown,
}) {
  var number = 0;
  final body = turns
      .map((turn) => turnHtml(turn, steps: steps, number: turn.prompt != null ? ++number : null, markdown: markdown))
      .join('\n');
  return '''<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escapeHtml(meta.title)}</title>
<style>
$_htmlStyle</style>
</head>
<body>
<main>
<h1>${escapeHtml(meta.title)}</h1>
<p class="meta">${escapeHtml(metaLine(meta))}</p>
$body
</main>
</body>
</html>
''';
}
