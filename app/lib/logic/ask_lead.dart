// 提問卡的上文。對應 web/src/askLead.ts：Claude Code（2.1.310）要等你回答提問，才把提問前面那段話連同提問寫進對話
// 紀錄；提問卻一開始就經 PermissionRequest hook 送到 Tap-Code，卡片出現時對話裡還沒有那段話。
//
// Claude Code 2.1.152 起由 MessageDisplay hook 在顯示回覆時交出原文，後端放在提問的 `lead`，這裡的 [freshLead] 決定要
// 不要顯示。舊版、舊的會話沒有這一項，改從終端讀（[askLead]）：提問表單上面那一塊「● 」開頭、後面縮排兩格的文字，去掉
// 記號與縮排，把終端照寬度折開的行接回段落。全螢幕畫面（`/tui fullscreen`）只留得下看得到的那幾列，說明太長時開頭已經
// 不在終端裡，讀不到。
import 'dart:math' as math;

import 'transcript.dart' show AssistantItem, Item;

/// Claude Code 每一塊輸出開頭的記號（舊版是 ⏺）。
final _bullet = RegExp(r'^[●⏺] ');

/// 工具呼叫那一塊：「● Bash(…)」「● Read(…)」「● server - tool (MCP)(…)」。
final _tool = RegExp(r'^[●⏺] ([A-Z][\w.]*\(|[\w.-]+ - [\w.-]+ \(MCP\))');

/// 提問表單上緣那條橫線。
final _rule = RegExp(r'^─{10,}$');

/// 自成一行、不接到上一行的：清單、標題、表格、引用。
final _ownLine = RegExp(r'^\s*([-*•+]\s|\d+[.)]\s|#|\||[│┃┌└├]|>)');

/// 表格的列：下一行也不接上來。
final _table = RegExp(r'[│┃|]');

/// 英數與西文標點：終端在空格處折行，接回時兩邊有一邊是西文就補回那個空格。
bool _latin(String? char) => char != null && RegExp(r'[\x21-\x7e]').hasMatch(char);

/// 一塊說明（去掉記號與縮排之後的每一行）接回段落：空行分段，清單、表格各自一行，其他折開的行接回去。
String _reflow(List<String> block) {
  final out = <String>[];
  var joinable = false;
  for (final line in block) {
    if (line.trim().isEmpty) {
      if (out.isNotEmpty && out.last != '') out.add('');
      joinable = false;
      continue;
    }
    if (joinable && !_ownLine.hasMatch(line)) {
      final last = out.last;
      final next = line.trimLeft();
      final glue = _latin(last.isEmpty ? null : last[last.length - 1]) || _latin(next.isEmpty ? null : next[0]);
      out[out.length - 1] = '$last${glue ? ' ' : ''}$next';
    } else {
      out.add(line);
    }
    joinable = !_table.hasMatch(line);
  }
  while (out.isNotEmpty && out.last == '') {
    out.removeLast();
  }
  return out.join('\n');
}

/// 從終端的每一列（由上到下）找出提問表單上面那一塊說明，傳回整理好的文字；找不到時傳回 null。
/// [question] 是第一題的題目：照它找表單在哪；找不到題目時用最後 60 列裡最下面那條橫線。
String? askLead(List<String> lines, [String? question]) {
  final rows = [for (final line in lines) line.replaceFirst(RegExp(r'\s+$'), '')];
  var anchor = -1;
  final trimmed = question?.trim() ?? '';
  final needle = trimmed.substring(0, math.min(24, trimmed.length));
  if (needle.isNotEmpty) {
    for (var index = rows.length - 1; index >= 0 && anchor < 0; index--) {
      if (rows[index].contains(needle)) anchor = index;
    }
  }
  var border = -1;
  final from = anchor >= 0 ? anchor : rows.length - 1;
  final lowest = anchor >= 0 ? math.max(0, anchor - 60) : math.max(0, rows.length - 60);
  for (var index = from; index >= lowest; index--) {
    if (_rule.hasMatch(rows[index].trim())) {
      border = index;
      break;
    }
  }
  if (border < 0) return null;
  // 往上收：一塊一塊「● 」開頭的說明；遇到工具呼叫、工具結果（⎿）或沒有縮排的列就停。
  final blocks = <List<String>>[];
  var current = <String>[];
  for (var index = border - 1; index >= 0; index--) {
    final row = rows[index];
    if (row.trim().isEmpty) {
      current.insert(0, '');
      continue;
    }
    // 「❯ 」是你的訊息。還沒收到說明時，它是工作中排隊的那一則，夾在說明與表單中間：連同它折開的縮排行一起跳過；
    // 收到說明之後才遇到的，是這一輪的提問，說明到這裡為止。
    if (row.startsWith('❯ ')) {
      if (blocks.isNotEmpty) break;
      current = [];
      continue;
    }
    if (_bullet.hasMatch(row)) {
      if (_tool.hasMatch(row)) break;
      current.insert(0, row.replaceFirst(_bullet, ''));
      blocks.insert(0, current);
      current = [];
      continue;
    }
    if (!row.startsWith('  ') || row.trimLeft().startsWith('⎿')) break;
    current.insert(0, row.substring(2));
  }
  final text = blocks.map(_reflow).where((block) => block.isNotEmpty).join('\n\n');
  return text.isEmpty ? null : text;
}

/// 比對用：不管空白與換行怎麼排（Markdown 原文與對話裡的寫法折行可能不同）。
String _squash(String text) => text.replaceAll(RegExp(r'\s+'), '');

/// CLI 交來的提問前說明（`Approval.lead`）要顯示的文字；不顯示時傳回 null：空的（這一輪提問前沒寫字），或對話裡已經
/// 有這一則（同一輪更早的回覆，中間跑過工具、提問前沒再寫字，已經寫進紀錄），不在卡片上重複。
String? freshLead(String? lead, List<Item> items) {
  final text = lead?.trim() ?? '';
  if (text.isEmpty) return null;
  final wanted = _squash(text);
  final recent = items.length > 40 ? items.sublist(items.length - 40) : items;
  final shown = recent.any((item) {
    if (item is! AssistantItem) return false;
    final said = _squash(item.text);
    // 很短的（「好。」）只認一模一樣的，免得別則回覆裡剛好有這幾個字就不顯示。
    return said == wanted || (wanted.length >= 20 && said.contains(wanted));
  });
  return shown ? null : text;
}
