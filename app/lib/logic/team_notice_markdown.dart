// 團隊通知卡片的兩行摘要與展開原文 Markdown 轉換純函式。
// - 兩行摘要（[summarizeNoticeDetail]）：略過整塊表格（含單行壓扁表格），開頭標題改為「标题：」接後文，清單項以「；」連接，
//   優先取第一個非標題段落；保留粗體與行內程式碼片段供元件按樣式繪製，去除連結與圖片語法、圍欄標記、引用、斜體、刪除線與跳脫字元。
// - 原文結構整理（[formatNoticeMarkdown]）：新格式（`markdown == true` 或 [isMarkdownNoticeText] 命中）直接交給 `MarkdownView` 不套推測規則；
//   舊紀錄保留既有多行圍欄程式碼（含清單內縮排圍欄），還原單行結論中的表格、標題與清單，確保多條進展各自獨立分段，並將無圍欄的驗證失敗日誌尾段包入文字圍欄。
import 'dart:math' as math;
import 'dart:typed_data' show Int32List, Uint32List;

// ── 繁簡等價折疊（僅供系統訊息結構比對與成員名配對，不改寫顯示原文） ──

const _zhTradChars =
    '並乾佈併來係個偽備傳僞價儘優內刪則劃動務匯區員問啓啟喚單圖團執報夥實審寫專對峯師帳幾庫彙後從憶應戶換據擱敗數斷於時暫曆會條構標機檔檢檯權歷歸沒測準瀏灣為無爲獨現產畫異當發盡盤確碼稱範籌紀約納純紙級紛細終組結絕絡給統綁經綫維網緒線編緩緻縮縱總績織繞繪繫繳繼續纖羣臨臺與舊著處號螢衝裏補裡製複規視覽觸計訊記設註評試話該誌認誤說調請論證譯護讀變讓資質賬軟輪轉這連週進運過達遞適遲遷選遺還邊銷錄錯錶鍵鍾鏈鐘長開閱闆關隊隻雙離雲頁項預頭額類颱驗體髮鬆麵麼點';
const _zhSimpChars =
    '并干布并来系个伪备传伪价尽优内删则划动务汇区员问启启唤单图团执报伙实审写专对峰师账几库汇后从忆应户换据搁败数断于时暂历会条构标机档检台权历归没测准浏湾为无为独现产画异当发尽盘确码称范筹纪约纳纯纸级纷细终组结绝络给统绑经线维网绪线编缓致缩纵总绩织绕绘系缴继续纤群临台与旧着处号荧冲里补里制复规视览触计讯记设注评试话该志认误说调请论证译护读变让资质账软轮转这连周进运过达递适迟迁选遗还边销录错表键钟链钟长开阅板关队只双离云页项预头额类台验体发松面么点';

/// 臺灣用語與簡體對應的詞彙折疊（長詞優先，僅涵蓋系統提示詞與常見角色名用語）。
const _zhPhraseFolds = <(String, String)>[
  ('使用者', '用户'),
  ('記憶體', '内存'),
  ('資料庫', '数据库'),
  ('伺服器', '服务器'),
  ('執行緒', '线程'),
  ('程式碼', '代码'),
  ('最佳化', '优化'),
  ('訊息', '消息'),
  ('傳送', '发送'),
  ('行程', '进程'),
  ('回報', '汇报'),
  ('資訊', '信息'),
  ('預設', '默认'),
  ('檔案', '文件'),
  ('專案', '项目'),
  ('介面', '接口'),
  ('軟體', '软件'),
  ('硬體', '硬件'),
  ('品質', '质量'),
  ('網路', '网络'),
  ('帳號', '账号'),
  ('效能', '性能'),
  ('支援', '支持'),
  ('視窗', '窗口'),
  ('螢幕', '屏幕'),
  ('鍵盤', '键盘'),
  ('滑鼠', '鼠标'),
  ('相容', '兼容'),
  ('除錯', '调试'),
  ('元件', '组件'),
  ('函式', '函数'),
  ('變數', '变量'),
  ('物件', '对象'),
  ('陣列', '数组'),
  ('游標', '光标'),
  ('回傳', '返回'),
  ('連結', '链接'),
  ('範例', '示例'),
  ('檢視', '查看'),
];

const _zhHasPhraseFlag = 0x10000;

final Map<int, List<(String, String)>> _zhPhraseByLead = () {
  final map = <int, List<(String, String)>>{};
  for (final pair in _zhPhraseFolds) {
    assert(pair.$2.length <= pair.$1.length);
    (map[pair.$1.codeUnitAt(0)] ??= []).add(pair);
  }
  return map;
}();

/// 合併單字折疊與詞彙首字旗標的緊湊查詢表：低 16 位為單字折疊結果（0 表示無單字對應），
/// [_zhHasPhraseFlag] 表示該字為 [_zhPhraseFolds] 至少一個詞彙的首字，供快速路徑零配置掃描。
final ({int base, Uint32List table}) _zhFoldTableInfo = () {
  assert(_zhTradChars.length == _zhSimpChars.length);
  var minCode = 0xFFFF;
  var maxCode = 0;
  for (var i = 0; i < _zhTradChars.length; i++) {
    final c = _zhTradChars.codeUnitAt(i);
    if (c < minCode) minCode = c;
    if (c > maxCode) maxCode = c;
  }
  for (final pair in _zhPhraseFolds) {
    final c = pair.$1.codeUnitAt(0);
    if (c < minCode) minCode = c;
    if (c > maxCode) maxCode = c;
  }
  final table = Uint32List(maxCode - minCode + 1);
  for (var i = 0; i < _zhTradChars.length; i++) {
    table[_zhTradChars.codeUnitAt(i) - minCode] = _zhSimpChars.codeUnitAt(i);
  }
  for (final pair in _zhPhraseFolds) {
    table[pair.$1.codeUnitAt(0) - minCode] |= _zhHasPhraseFlag;
  }
  return (base: minCode, table: table);
}();

(String, String)? _matchZhPhrase(String text, int index, int leadCode) {
  final phrases = _zhPhraseByLead[leadCode];
  if (phrases == null) return null;
  for (final pair in phrases) {
    if (text.startsWith(pair.$1, index)) return pair;
  }
  return null;
}

/// 掃描 [text] 中第一個需要折疊的詞彙或繁體字位置；全為無須折疊的字元時回傳 -1（零配置）。
int _findFirstZhFold(String text) {
  final info = _zhFoldTableInfo;
  final base = info.base;
  final table = info.table;
  final tableLen = table.length;
  final len = text.length;
  for (var i = 0; i < len; i++) {
    final code = text.codeUnitAt(i);
    final idx = code - base;
    if (idx >= 0 && idx < tableLen) {
      final entry = table[idx];
      if (entry != 0) {
        if ((entry & _zhHasPhraseFlag) != 0 && _matchZhPhrase(text, i, code) != null) {
          return i;
        }
        if ((entry & 0xFFFF) != 0) {
          return i;
        }
      }
    }
  }
  return -1;
}

/// 將文字折疊為簡體等價形式供比對使用，同時保留每個折疊位置對應回原文的 UTF-16 索引，
/// 讓比對固定樣板時只需維護單一簡體寫法，且切出的正文／摘錄仍維持原文不變。
class FoldedTeamText {
  factory FoldedTeamText(String original) {
    final firstHit = _findFirstZhFold(original);
    if (firstHit < 0) return FoldedTeamText._(original, original, null);

    final info = _zhFoldTableInfo;
    final base = info.base;
    final table = info.table;
    final tableLen = table.length;
    final len = original.length;
    final out = StringBuffer();
    if (firstHit > 0) out.write(original.substring(0, firstHit));
    final starts = Int32List(len + 1);
    for (var k = 0; k < firstHit; k++) {
      starts[k] = k;
    }
    var outLen = firstHit;
    var i = firstHit;
    while (i < len) {
      final code = original.codeUnitAt(i);
      final idx = code - base;
      if (idx >= 0 && idx < tableLen) {
        final entry = table[idx];
        if (entry != 0) {
          if ((entry & _zhHasPhraseFlag) != 0) {
            final hit = _matchZhPhrase(original, i, code);
            if (hit != null) {
              final rep = hit.$2;
              for (var j = 0; j < rep.length; j++) {
                out.writeCharCode(rep.codeUnitAt(j));
                starts[outLen++] = i;
              }
              i += hit.$1.length;
              continue;
            }
          }
          final mapped = entry & 0xFFFF;
          if (mapped != 0) {
            out.writeCharCode(mapped);
            starts[outLen++] = i;
            i++;
            continue;
          }
        }
      }
      out.writeCharCode(code);
      starts[outLen++] = i;
      i++;
    }
    starts[outLen] = len;
    return FoldedTeamText._(original, out.toString(), Int32List.sublistView(starts, 0, outLen + 1));
  }

  const FoldedTeamText._(this.original, this.text, this._starts);

  final String original;
  final String text;
  final Int32List? _starts;

  /// 將 [text] 中的 UTF-16 索引映射回 [original] 的對應邊界索引。
  int originIndex(int foldedIndex) {
    final starts = _starts;
    if (starts == null) return foldedIndex;
    if (foldedIndex <= 0) return 0;
    if (foldedIndex >= text.length) return original.length;
    return starts[foldedIndex];
  }

  /// 依折疊文字中的 `[start, end)` 範圍自 [original] 擷取未改寫的原文片段。
  String sliceOrigin(int start, [int? end]) =>
      original.substring(originIndex(start), end == null ? null : originIndex(end));
}

/// 僅取繁簡等價折疊後的文字供比對（不需要映射回原文索引時使用，不建立索引表）。
String foldTeamZh(String text) {
  final firstHit = _findFirstZhFold(text);
  if (firstHit < 0) return text;

  final info = _zhFoldTableInfo;
  final base = info.base;
  final table = info.table;
  final tableLen = table.length;
  final len = text.length;
  final out = StringBuffer();
  if (firstHit > 0) out.write(text.substring(0, firstHit));
  var i = firstHit;
  while (i < len) {
    final code = text.codeUnitAt(i);
    final idx = code - base;
    if (idx >= 0 && idx < tableLen) {
      final entry = table[idx];
      if (entry != 0) {
        if ((entry & _zhHasPhraseFlag) != 0) {
          final hit = _matchZhPhrase(text, i, code);
          if (hit != null) {
            out.write(hit.$2);
            i += hit.$1.length;
            continue;
          }
        }
        final mapped = entry & 0xFFFF;
        if (mapped != 0) {
          out.writeCharCode(mapped);
          i++;
          continue;
        }
      }
    }
    out.writeCharCode(code);
    i++;
  }
  return out.toString();
}

/// 團隊通知兩行摘要中的文字樣式。
enum TeamNoticeSpanStyle { plain, bold, code }

/// 團隊通知兩行摘要的一個片段。
typedef TeamNoticeSpan = ({String text, TeamNoticeSpanStyle style});

// 注意：不開 multiLine，避免 `$` 在第一行行尾即成立而截斷多行圍欄程式碼區塊。
// 支援行首可選縮排（含清單內縮排圍欄）；反引號與波浪號分開配對，避免未參與匹配的反向參照提前截斷，且反引號資訊字串不含反引號以防誤吃單行 ```code```。
final _fenceBlock = RegExp(
  r'(?:^|\n)[ \t]*(?:(`{3,})([^`\n]*)\n([\s\S]*?)(?:\n[ \t]*\1`*(?=[ \t]*(?:\n|$))|$)|(~{3,})([^\n]*)\n([\s\S]*?)(?:\n[ \t]*\4~*(?=[ \t]*(?:\n|$))|$))',
);
final _inlineFence = RegExp(r'(`{3,})(?:[A-Za-z0-9_+-]+[ \t]+)?([\s\S]+?)\1');
final _escapedChar = RegExp(r'\\([\\`*_{}\[\]()#+\-.!~|<>])');
final _completeImage = RegExp(r'!\[\s*([^\]]*?)\s*\]\((?:[^()\s]|\([^()\s]*\))*\)');
final _completeLink = RegExp(r'\[\s*([^\]]+?)\s*\]\((?:[^()\s]|\([^()\s]*\))*\)');
final _refLink = RegExp(r'\[\s*([^\]]+?)\s*\]\[[^\]]*\]');
final _truncatedMedia = RegExp(r'!?\[\s*([^\]]+?)\s*\]\([^\s)]*?(…)?\s*$');
final _autoLink = RegExp(r'<((?:https?|mailto|file):[^>\s]+)>', caseSensitive: false);
final _tableSepSegment = RegExp(r'(?:^|\n|\s)\|?(?:\s*:?-{2,}:?\s*\|)+\s*(?::?-{2,}:?\s*)?(?=\s|$)');
final _hrSegment = RegExp(r'(?:^|\n|\s)(?:---+|\*\*\*+|___+)(?=\s|$)');
final _blockquotePrefix = RegExp(r'^[ \t]*(?:>[ \t]*)+');
final _italicStar = RegExp(r'(?<!\*)\*(?!\s|\*)([^*\n]+?)(?<!\s|\*)\*(?!\*)');
final _italicUnderscore = RegExp(r'(?<!\w)_(?!\s)([^_\n]+?)(?<!\s)_(?!\w)');
final _strikeToken = RegExp(r'~~(?!\s)([^~\n]+?)(?<!\s)~~');
final _codeSlotPattern = RegExp('\uE000C(\\d+)\uE001');
final _escapeSlotPattern = RegExp('\uE000E(\\d+)\uE001');
final _anySlotOrToken = RegExp(
  '\uE000C(\\d+)\uE001|\\*\\*\\*(.+?)\\*\\*\\*|(?<!\\w)___(.+?)___(?!\\w)|\\*\\*(.+?)\\*\\*|(?<!\\w)__(.+?)__(?!\\w)',
);

final _pureTableSepLine = RegExp(r'^[ \t]*\|?(?:\s*:?-+:?\s*\|)+\s*(?::?-+:?\s*)?[ \t]*$');
final _inlineTableSep = RegExp(r'\|(?:\s*:?-+:?\s*\|)+');

sealed class _SummaryBlock {
  const _SummaryBlock();
}

final class _HeadingBlock extends _SummaryBlock {
  const _HeadingBlock(this.text);
  final String text;
}

final class _ParagraphBlock extends _SummaryBlock {
  const _ParagraphBlock(this.text, {this.standaloneBold = false});
  final String text;
  final bool standaloneBold;
}

final class _ListBlock extends _SummaryBlock {
  _ListBlock(this.items);
  final List<String> items;
}

final class _CodeFenceBlock extends _SummaryBlock {
  const _CodeFenceBlock(this.slot);
  final String slot;
}

/// 將通知補充摘要（成員結論、受阻原因、角色說明等）轉成最多兩行顯示用的樣式片段：
/// - 略過整塊表格（含單行壓扁表格），不攤平表格內容；
/// - 開頭的標題改為「标题：」接後文；
/// - 清單項之間用「；」接起來；
/// - 優先取第一個非標題段落；
/// - 保留粗體與行內程式碼樣式，去除連結語法與其他標記。
List<TeamNoticeSpan> summarizeNoticeDetail(String raw) {
  if (raw.trim().isEmpty) return const [];
  var working = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final hadNewlines = working.contains('\n');
  // 避開原文極少數情況下可能含有的私用區標記字元。
  working = working.replaceAll('\uE000', '').replaceAll('\uE001', '');

  final codes = <String>[];
  String putCode(String content) {
    final cleaned = content.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty) return ' ';
    final index = codes.length;
    codes.add(cleaned);
    return '\uE000C$index\uE001';
  }

  // 先保護圍欄程式碼與行內反引號程式碼，避免內部符號在去除表格、標題或清單時被誤刪。
  // 多行圍欄標記為獨立區塊 \uE000F，使摘要優先選取文字段落或清單，僅在冒號引導或無其他文字時才取圍欄程式碼。
  working = working.replaceAllMapped(_fenceBlock, (m) {
    final body = (m.group(3) ?? m.group(6) ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (body.isEmpty) return '\n';
    final index = codes.length;
    codes.add(body);
    return '\n\uE000F$index\uE001\n';
  });
  working = working.replaceAllMapped(_inlineFence, (m) => putCode(m.group(2) ?? ''));
  working = _replaceInlineCodeSpans(working, putCode, stripTruncatedTail: true);

  // 保護跳脫字元（例如 \* 不參與粗斜體配對，最後還原為字面字元）。
  final escapes = <String>[];
  working = working.replaceAllMapped(_escapedChar, (m) {
    final index = escapes.length;
    escapes.add(m.group(1)!);
    return '\uE000E$index\uE001';
  });

  // 去除圖片與連結語法（含文末因截斷而未閉合的連結），保留顯示文字與內含的行內程式碼佔位。
  working = working.replaceAllMapped(_completeImage, (m) => m.group(1) ?? '');
  working = working.replaceAllMapped(_completeLink, (m) => m.group(1) ?? '');
  working = working.replaceAllMapped(_refLink, (m) => m.group(1) ?? '');
  working = working.replaceAllMapped(_truncatedMedia, (m) => '${m.group(1) ?? ''}${m.group(2) ?? ''}');
  working = working.replaceAllMapped(_autoLink, (m) => m.group(1) ?? '');

  // 略過整塊表格（多行與單行壓扁表格），並將水平分隔線轉為段落分隔。
  working = _stripTablesForSummary(working);
  working = working.replaceAll(_hrSegment, '\n\n');

  final blocks = _parseSummaryBlocks(working, singleLine: !hadNewlines);
  final selected = _selectSummaryText(blocks);
  if (selected.trim().isEmpty) return const [];

  return _renderSummarySpans(selected, codes, escapes);
}

/// 將通知補充摘要轉為無 Markdown 符號的純文字（供讀屏語意標籤與純文字比對使用）。
String noticeDetailPlainText(String raw) => summarizeNoticeDetail(raw).map((span) => span.text).join();

/// 找出並移除摘要中的整塊表格（含表頭列、分隔列與資料列）。
String _stripTablesForSummary(String input) {
  // 1. 先處理單行壓扁的 GFM 表格。
  final afterInline = <String>[];
  for (var line in input.split('\n')) {
    while (true) {
      final sepMatch = _inlineTableSep.firstMatch(line);
      if (sepMatch == null) break;
      final bounds = _locateInlineTableBounds(line, sepMatch);
      if (bounds == null) break;
      final prefix = line.substring(0, bounds.$1).trimRight();
      final suffix = line.substring(bounds.$2).trimLeft();
      line = [if (prefix.isNotEmpty) prefix, if (suffix.isNotEmpty) suffix].join('\n\n');
    }
    afterInline.add(line);
  }

  // 2. 再處理標準多行 GFM 表格。
  final lines = afterInline.join('\n').split('\n');
  final skip = List<bool>.filled(lines.length, false);
  for (var i = 0; i < lines.length; i++) {
    if (!_pureTableSepLine.hasMatch(lines[i])) continue;
    skip[i] = true;
    if (i > 0 && lines[i - 1].contains('|')) {
      skip[i - 1] = true;
    }
    for (var j = i + 1; j < lines.length; j++) {
      final t = lines[j].trim();
      if (t.isEmpty || !t.contains('|')) break;
      skip[j] = true;
    }
  }
  final kept = <String>[
    for (var i = 0; i < lines.length; i++)
      if (!skip[i]) lines[i] else '',
  ];
  // 清理因文末截斷而殘留的孤立表格分隔片段。
  return kept.join('\n').replaceAll(_tableSepSegment, '\n');
}

/// 解析摘要文字為標題、段落與清單區塊。
List<_SummaryBlock> _parseSummaryBlocks(String input, {required bool singleLine}) {
  // 將單行中壓扁的 ATX 標題切到新行。
  final expanded = input.replaceAllMapped(RegExp(r'(?:^|(?<=\S)\s+)(#{1,6}\s+)'), (m) => '\n${m.group(1)!}');
  final rawLines = expanded.split('\n');
  final queue = <String>[...rawLines];
  final blocks = <_SummaryBlock>[];

  void addListItem(String item) {
    final cleaned = item.trim();
    if (cleaned.isEmpty) return;
    if (blocks.isNotEmpty && blocks.last is _ListBlock) {
      (blocks.last as _ListBlock).items.add(cleaned);
    } else {
      blocks.add(_ListBlock([cleaned]));
    }
  }

  void addParagraph(String text, {bool standaloneBold = false}) {
    final cleaned = text.trim();
    if (cleaned.isEmpty) return;
    blocks.add(_ParagraphBlock(cleaned, standaloneBold: standaloneBold));
  }

  var idx = 0;
  var prevBlank = true;
  while (idx < queue.length) {
    var line = queue[idx++].replaceFirst(_blockquotePrefix, '').trim();
    if (line.isEmpty) {
      prevBlank = true;
      continue;
    }

    // 0. 獨立多行圍欄程式碼區塊。
    final fenceSlotMatch = RegExp('^\uE000F(\\d+)\uE001\$').firstMatch(line);
    if (fenceSlotMatch != null) {
      blocks.add(_CodeFenceBlock('\uE000C${fenceSlotMatch.group(1)!}\uE001'));
      prevBlank = false;
      continue;
    }

    // 1. 標題行。
    final headingMatch = RegExp(r'^(#{1,6})\s+([\s\S]+)$').firstMatch(line);
    if (headingMatch != null) {
      final body = headingMatch.group(2)!.replaceFirst(RegExp(r'\s+#+\s*$'), '').trim();
      final split = _splitCollapsedHeading(body, forceWordSplit: singleLine);
      if (split != null) {
        final headText = _stripHeadingMarkerText(split.$1);
        if (headText.isNotEmpty) blocks.add(_HeadingBlock(headText));
        queue.insert(idx, split.$2);
      } else {
        final headText = _stripHeadingMarkerText(body);
        if (headText.isNotEmpty) blocks.add(_HeadingBlock(headText));
      }
      prevBlank = false;
      continue;
    }

    // 2. 單行壓扁的有序清單（同時含有依序出現的 1. … 2. …）。
    final inlineOrdered = _extractInlineOrderedList(line);
    if (inlineOrdered != null) {
      if (inlineOrdered.$1.isNotEmpty) {
        addParagraph(inlineOrdered.$1, standaloneBold: _isStandaloneBoldHeading(inlineOrdered.$1));
      }
      for (final item in inlineOrdered.$2) {
        addListItem(item);
      }
      prevBlank = false;
      continue;
    }

    // 3. 單行壓扁的無序清單（排除 1 - 2 天 這類數字區間）。
    final inlineBullets = _extractInlineBulletList(line);
    if (inlineBullets != null) {
      if (inlineBullets.$1.isNotEmpty) {
        addParagraph(inlineBullets.$1, standaloneBold: _isStandaloneBoldHeading(inlineBullets.$1));
      }
      for (final item in inlineBullets.$2) {
        addListItem(item);
      }
      prevBlank = false;
      continue;
    }

    // 4. 標準多行清單項（行首無序清單，或與上下文構成列表的行首有序清單）。
    final bulletMatch = RegExp(r'^[-*+]\s+(?:\[[ xX]\]\s+)?([\s\S]+)$').firstMatch(line);
    if (bulletMatch != null) {
      addListItem(bulletMatch.group(1)!);
      prevBlank = false;
      continue;
    }
    final orderedMatch = RegExp(r'^(\d{1,2})[.)]\s+([\s\S]+)$').firstMatch(line);
    if (orderedMatch != null && !singleLine) {
      final numVal = int.tryParse(orderedMatch.group(1)!) ?? 0;
      final prevIsList = blocks.isNotEmpty && blocks.last is _ListBlock;
      final nextIsList = idx < queue.length && RegExp(r'^[ \t]*(?:[-*+]|\d{1,2}[.)])\s+\S').hasMatch(queue[idx]);
      if (numVal == 1 || prevIsList || nextIsList) {
        addListItem(orderedMatch.group(2)!);
        prevBlank = false;
        continue;
      }
    }

    // 5. 獨立一行的粗體小標（如 **修改摘要**、**修改摘要：**，Codex 等 CLI 常用此格式代標題）。
    final isStandaloneBold = _isStandaloneBoldHeading(line);

    // 6. 一般段落（僅緊鄰非空行的普通文字合併為同一段；遇空行或獨立粗體小標不併段）。
    if (!singleLine &&
        !prevBlank &&
        !isStandaloneBold &&
        blocks.isNotEmpty &&
        blocks.last is _ParagraphBlock &&
        !(blocks.last as _ParagraphBlock).standaloneBold) {
      final prev = (blocks.removeLast() as _ParagraphBlock).text;
      addParagraph('$prev $line');
    } else {
      addParagraph(line, standaloneBold: isStandaloneBold);
    }
    prevBlank = false;
  }
  return blocks;
}

bool _isStandaloneBoldHeading(String line) {
  if (line.length <= 4) return false;
  String? inner;
  if (line.startsWith('**') && line.endsWith('**')) {
    final s = line.substring(2, line.length - 2).trim();
    if (s.isNotEmpty && !s.contains('**')) inner = s;
  } else if (line.startsWith('__') && line.endsWith('__')) {
    final s = line.substring(2, line.length - 2).trim();
    if (s.isNotEmpty && !s.contains('__')) inner = s;
  }
  if (inner == null || inner.length > 36) return false;
  // 結尾為句號、問號、驚嘆號者視為完整句子而非小標。
  return !RegExp(r'[。！？.!?]$').hasMatch(inner);
}

String _stripHeadingMarkerText(String text) {
  // 去除標題外層常見的粗體包覆，避免變成「标题：」前綴時多餘加粗。
  var t = text.trim();
  if (t.startsWith('**') && t.endsWith('**') && t.length > 4 && !t.substring(2, t.length - 2).contains('**')) {
    t = t.substring(2, t.length - 2).trim();
  } else if (t.startsWith('__') && t.endsWith('__') && t.length > 4 && !t.substring(2, t.length - 2).contains('__')) {
    t = t.substring(2, t.length - 2).trim();
  }
  return t;
}

const _bareReportLabels = {'回报：', '回报:', '回報：', '回報:'};
const _bareReplyLabels = {'本轮最后回复：', '本轮最后回复:', '本輪最後回覆：', '本輪最後回覆:', '本輪最後回復：', '本輪最後回復:'};

bool _isBareReportLabel(String text) => _bareReportLabels.contains(text.trim());
bool _isBareReplyLabel(String text) => _bareReplyLabels.contains(text.trim());
bool _startsWithReplyLabel(String text) {
  final t = text.trim();
  return _bareReplyLabels.any(t.startsWith);
}

/// 依摘要規則選出要顯示的文字：開頭標題（或獨立粗體小標）改為「标题：」接後文，清單項用「；」連接，優先取第一個非標題段落。
String _selectSummaryText(List<_SummaryBlock> blocks) {
  if (blocks.isEmpty) return '';

  String? leadHeading;
  var proseIdx = -1;
  var fenceIdx = -1;
  for (var i = 0; i < blocks.length; i++) {
    final b = blocks[i];
    if (b is _HeadingBlock) {
      if (proseIdx < 0 && fenceIdx < 0) leadHeading = b.text;
    } else if (b is _ParagraphBlock && b.standaloneBold && proseIdx < 0 && fenceIdx < 0 && i + 1 < blocks.length) {
      // 獨立一行的粗體小標且後方尚有其他內容區塊時，視同標題套用「标题：」規則；若為唯一區塊則保留粗體正文。
      leadHeading = _stripHeadingMarkerText(b.text);
    } else if (b is _CodeFenceBlock) {
      fenceIdx = fenceIdx < 0 ? i : fenceIdx;
    } else {
      proseIdx = i;
      break;
    }
  }

  final contentIdx = proseIdx >= 0 ? proseIdx : fenceIdx;

  // 整段只有標題沒有其他內容時，直接顯示標題文字（不加尾端冒號）。
  if (contentIdx < 0) {
    return leadHeading ?? '';
  }

  String formatList(List<String> items) => items
      .map((item) => item.trim().replaceFirst(RegExp(r'[。；;]+$'), '').trim())
      .where((item) => item.isNotEmpty)
      .join('；');

  String body;
  final first = blocks[contentIdx];
  if (first is _ParagraphBlock) {
    body = first.text.trim();
    // 若第一段是以冒號結尾的引導語（如「修复如下：」「统计：」「回报：」），接上下一個內容區塊（含清單、段落、圍欄程式碼或標題）。
    // 後端 `merge_done_summary` 會把結構化回報包成「回报：\n### 提交\n…」，後方緊接標題區塊時需遞迴取出第一行內容；
    // 若冒號後方真的沒有任何內容（例如僅有被略過的表格或空段），不保留孤立的「回报：」以免進度列出現空冒號。
    if (body.endsWith('：') || body.endsWith(':')) {
      final isReportLabel = _isBareReportLabel(body);
      var appended = '';
      if (contentIdx + 1 < blocks.length) {
        final next = blocks[contentIdx + 1];
        if (next is _ListBlock) {
          appended = formatList(next.items);
        } else if (next is _CodeFenceBlock) {
          appended = next.slot;
        } else if (next is _HeadingBlock || (next is _ParagraphBlock && next.standaloneBold)) {
          appended = _selectSummaryText(blocks.sublist(contentIdx + 1));
        } else if (next is _ParagraphBlock) {
          final nextText = next.text.trim();
          if (isReportLabel && _startsWithReplyLabel(nextText)) {
            return _selectSummaryText(blocks.sublist(contentIdx + 1));
          }
          appended = (nextText.endsWith('：') || nextText.endsWith(':'))
              ? _selectSummaryText(blocks.sublist(contentIdx + 1))
              : nextText;
        }
      }
      if (appended.isNotEmpty) {
        body = '$body$appended';
      } else if (isReportLabel || _isBareReplyLabel(body)) {
        body = '';
      }
    }
  } else if (first is _ListBlock) {
    body = formatList(first.items);
  } else if (first is _CodeFenceBlock) {
    body = first.slot;
  } else {
    body = '';
  }

  if (body.isEmpty) return leadHeading ?? '';
  if (leadHeading != null && leadHeading.isNotEmpty) {
    final cleanHead = leadHeading.replaceFirst(RegExp(r'[：:]+$'), '').trim();
    if (cleanHead.isNotEmpty) {
      return '$cleanHead：$body';
    }
  }
  return body;
}

List<TeamNoticeSpan> _renderSummarySpans(String selected, List<String> codes, List<String> escapes) {
  final rawSpans = <TeamNoticeSpan>[];
  void pushPlainOrBold(String segment, TeamNoticeSpanStyle baseStyle) {
    if (segment.isEmpty) return;
    var cleaned = segment;
    cleaned = cleaned.replaceAllMapped(_strikeToken, (m) => m.group(1) ?? '');
    cleaned = cleaned.replaceAllMapped(_italicStar, (m) => m.group(1) ?? '');
    cleaned = cleaned.replaceAllMapped(_italicUnderscore, (m) => m.group(1) ?? '');
    // 文末被硬截斷而殘留的未配對粗體記號去掉，不露出孤立星號。
    cleaned = cleaned.replaceAll('**', '');
    var cursor = 0;
    for (final match in _codeSlotPattern.allMatches(cleaned)) {
      if (match.start > cursor) {
        rawSpans.add((text: cleaned.substring(cursor, match.start), style: baseStyle));
      }
      final idx = int.parse(match.group(1)!);
      rawSpans.add((text: codes[idx], style: TeamNoticeSpanStyle.code));
      cursor = match.end;
    }
    if (cursor < cleaned.length) {
      rawSpans.add((text: cleaned.substring(cursor), style: baseStyle));
    }
  }

  var pos = 0;
  for (final match in _anySlotOrToken.allMatches(selected)) {
    if (match.start > pos) {
      pushPlainOrBold(selected.substring(pos, match.start), TeamNoticeSpanStyle.plain);
    }
    if (match.group(1) case final codeIdx?) {
      rawSpans.add((text: codes[int.parse(codeIdx)], style: TeamNoticeSpanStyle.code));
    } else {
      final boldInner = match.group(2) ?? match.group(3) ?? match.group(4) ?? match.group(5) ?? '';
      pushPlainOrBold(boldInner, TeamNoticeSpanStyle.bold);
    }
    pos = match.end;
  }
  if (pos < selected.length) {
    pushPlainOrBold(selected.substring(pos), TeamNoticeSpanStyle.plain);
  }

  String restoreEscapes(String s) => s.replaceAllMapped(_escapeSlotPattern, (m) => escapes[int.parse(m.group(1)!)]);

  // 壓縮空白並合併相鄰同樣式片段，去頭尾空白。
  final normalized = <TeamNoticeSpan>[];
  var prevEndedWithSpace = true;
  for (final span in rawSpans) {
    if (span.style == TeamNoticeSpanStyle.code) {
      final codeText = restoreEscapes(span.text).trim();
      if (codeText.isEmpty) continue;
      normalized.add((text: codeText, style: TeamNoticeSpanStyle.code));
      prevEndedWithSpace = false;
      continue;
    }
    var text = restoreEscapes(span.text).replaceAll(RegExp(r'\s+'), ' ');
    if (prevEndedWithSpace && text.startsWith(' ')) {
      text = text.substring(1);
    }
    if (text.isEmpty) continue;
    prevEndedWithSpace = text.endsWith(' ');
    if (normalized.isNotEmpty && normalized.last.style == span.style) {
      final prev = normalized.removeLast();
      normalized.add((text: '${prev.text}$text', style: span.style));
    } else {
      normalized.add((text: text, style: span.style));
    }
  }

  while (normalized.isNotEmpty && normalized.last.style != TeamNoticeSpanStyle.code) {
    final last = normalized.removeLast();
    final trimmed = last.text.trimRight();
    if (trimmed.isNotEmpty) {
      normalized.add((text: trimmed, style: last.style));
      break;
    }
  }
  while (normalized.isNotEmpty && normalized.first.style != TeamNoticeSpanStyle.code) {
    final first = normalized.removeAt(0);
    final trimmed = first.text.trimLeft();
    if (trimmed.isNotEmpty) {
      normalized.insert(0, (text: trimmed, style: first.style));
      break;
    }
  }
  return normalized;
}

/// 從單行文字中擷取壓扁的有序清單（必須依序出現 1. … 2. …，且 1. 位於開頭或句末標點之後）。
/// 句中的「失败 0. 已提交」「Step 3) done」「4.3 分钟」不會匹配。
(String prefix, List<String> items)? _extractInlineOrderedList(String line) {
  final firstMatch = RegExp(r'(?:^|(?<=[。；：！？.!?:）)】])\s*)1([.)])\s+(?=\S)').firstMatch(line);
  if (firstMatch == null) return null;
  final punct = RegExp.escape(firstMatch.group(1)!);
  final secondRe = RegExp('\\s+2$punct\\s+(?=\\S)');
  if (!secondRe.hasMatch(line.substring(firstMatch.end))) return null;

  final prefix = line.substring(0, firstMatch.start).trim();
  final starts = <(int, int)>[(firstMatch.start, firstMatch.end)];
  var cursor = firstMatch.end;
  var nextNum = 2;
  while (cursor < line.length) {
    final m = RegExp('\\s+$nextNum$punct\\s+(?=\\S)').firstMatch(line.substring(cursor));
    if (m == null) break;
    starts.add((cursor + m.start, cursor + m.end));
    cursor += m.end;
    nextNum++;
  }
  final items = <String>[
    for (var i = 0; i < starts.length; i++)
      line.substring(starts[i].$2, i + 1 < starts.length ? starts[i + 1].$1 : line.length).trim(),
  ];
  return (prefix, items);
}

/// 從單行文字中擷取壓扁的無序清單，排除「1 - 2 天」這類數字範圍與 `--flag` 選項。
(String prefix, List<String> items)? _extractInlineBulletList(String line) {
  final trimmed = line.trimLeft();
  final startsWithBullet = RegExp(r'^[-*+]\s+(?:\[[ xX]\]\s+)?(?=\S)').firstMatch(trimmed);

  // 找出所有非數字區間的行內「 - 」位置。
  final inlinePositions = <(int, int)>[];
  for (final m in RegExp(r'\s+-\s+(?:\[[ xX]\]\s+)?(?=\S)').allMatches(line)) {
    final beforeIdx = m.start - 1;
    final afterIdx = m.end;
    final prevIsDigit = beforeIdx >= 0 && _isAsciiDigit(line.codeUnitAt(beforeIdx));
    final nextIsDigit = afterIdx < line.length && _isAsciiDigit(line.codeUnitAt(afterIdx));
    if (prevIsDigit && nextIsDigit) continue;
    inlinePositions.add((m.start, m.end));
  }

  if (startsWithBullet != null) {
    final leadOffset = line.length - trimmed.length;
    final all = <(int, int)>[(leadOffset, leadOffset + startsWithBullet.end), ...inlinePositions];
    final items = <String>[
      for (var i = 0; i < all.length; i++)
        line.substring(all[i].$2, i + 1 < all.length ? all[i + 1].$1 : line.length).trim(),
    ];
    return ('', items);
  }

  if (inlinePositions.length >= 2) {
    final prefix = line.substring(0, inlinePositions.first.$1).trim();
    final items = <String>[
      for (var i = 0; i < inlinePositions.length; i++)
        line
            .substring(inlinePositions[i].$2, i + 1 < inlinePositions.length ? inlinePositions[i + 1].$1 : line.length)
            .trim(),
    ];
    return (prefix, items);
  }
  return null;
}

bool _isAsciiDigit(int codeUnit) => codeUnit >= 0x30 && codeUnit <= 0x39;

/// 切開被壓在同一行的「標題 + 清單」或「標題 + 正文句子」。
(String heading, String rest)? _splitCollapsedHeading(String headingBody, {required bool forceWordSplit}) {
  // 1. 標題後面緊跟著無序或有序清單。
  final listAfter = RegExp(r'^((?:\d+[.、]\s*)?[^\n]+?)\s+((?:[-*+]\s+\S|1[.)]\s+\S[\s\S]*\s+2[.)]\s+\S)[\s\S]*)$')
      .firstMatch(headingBody);
  if (listAfter != null) {
    return (listAfter.group(1)!.trim(), listAfter.group(2)!.trim());
  }

  // 2. 來自單行壓扁結論（或同行內含句讀標點如「，」「。」「；」），僅在第一個詞含中日韓文字時切開短標題詞與正文，
  // 避免英文多字標題（如「## Root cause analysis …」）被誤切成單字標題。
  final hasSentencePunct = RegExp(r'[，。；！？]').hasMatch(headingBody);
  if (forceWordSplit || hasSentencePunct) {
    final wordSplit = RegExp(r'^((?:\d+[.、]\s*)?[^\s#，。；：！？,.;:!?]{1,24})\s+([\s\S]+)$').firstMatch(headingBody);
    if (wordSplit != null) {
      final head = wordSplit.group(1)!.trim();
      if (RegExp(r'[\u4E00-\u9FFF\u3400-\u4DBF]').hasMatch(head)) {
        return (head, wordSplit.group(2)!.trim());
      }
    }
  }
  return null;
}

bool _isAtLineStart(String input, int index) {
  var p = index - 1;
  while (p >= 0 && (input.codeUnitAt(p) == 0x20 || input.codeUnitAt(p) == 0x09)) {
    p--;
  }
  return p < 0 || input.codeUnitAt(p) == 0x0A;
}

String _replaceInlineCodeSpans(
  String input,
  String Function(String content) onCode, {
  required bool stripTruncatedTail,
}) {
  final out = StringBuffer();
  var i = 0;
  while (i < input.length) {
    if (input.codeUnitAt(i) != 0x60) {
      out.write(input[i]);
      i++;
      continue;
    }
    var ticks = 0;
    while (i + ticks < input.length && input.codeUnitAt(i + ticks) == 0x60) {
      ticks++;
    }
    final delim = '`' * ticks;
    // 行首（含縮排）出現 3 個以上反引號時，若同一行內沒有對應的閉合反引號，視為多行圍欄標記而非跨行行內程式碼。
    final fenceLineStart = ticks >= 3 && _isAtLineStart(input, i);
    final lineEnd = fenceLineStart ? input.indexOf('\n', i + ticks) : -1;
    final searchLimit = fenceLineStart ? (lineEnd < 0 ? input.length : lineEnd) : input.length;
    var searchFrom = i + ticks;
    var foundEnd = -1;
    while (searchFrom < searchLimit) {
      final candidate = input.indexOf(delim, searchFrom);
      if (candidate < 0 || candidate >= searchLimit) break;
      final beforeOk = candidate == 0 || input.codeUnitAt(candidate - 1) != 0x60;
      final afterPos = candidate + ticks;
      final afterOk = afterPos >= input.length || input.codeUnitAt(afterPos) != 0x60;
      if (beforeOk && afterOk) {
        foundEnd = candidate;
        break;
      }
      searchFrom = candidate + 1;
    }
    if (foundEnd >= 0) {
      var content = input.substring(i + ticks, foundEnd);
      if (content.length >= 2 && content.startsWith(' ') && content.endsWith(' ') && content.trim().isNotEmpty) {
        content = content.substring(1, content.length - 1);
      }
      out.write(onCode(content));
      i = foundEnd + ticks;
      continue;
    }
    if (stripTruncatedTail && ticks == 1 && input.endsWith('…') && !input.substring(i + 1).contains('\n')) {
      final tail = input.substring(i + 1, input.length - 1);
      if (tail.trim().isNotEmpty) {
        out.write(onCode(tail));
        out.write('…');
        break;
      }
    }
    out.write(delim);
    i += ticks;
  }
  return out.toString();
}

// ── 通知原文 Markdown 結構整理 ──

final _directVerifyHeader = RegExp(r'^(?:【(?:Tap-Code )?验证结果】|\[验证结果\])\s*.+? · (?:通过|失败|已中断)(?: · 用时 \d+ 分钟)?$');
final _blockStartLine = RegExp(r'^[ \t]*(?:#{1,6}\s|[-*+]\s|1[.)]\s|>\s|\||`{3,}|~{3,}|---+$|\*\*\*+$|___+$)');
final _sectionBreakLine = RegExp(
  r'^(?:【Tap-Code |【(?:团队通知|团队说明|团队规则|团队规则已更新|角色说明|角色说明已更新|验证结果|团队看守|资源提醒|附加内容（续）|私人工作评价)】|接下来：|（另有 |查看任务：|请按成员的近期工作|成员「.+?」（会话 ID：|以下是用户的消息：|以下是本次的消息：)',
);
final _noticeEntryLine = RegExp(r'^\d+\.\s+(?:「|成员「|\[验证结果\]|用户)');

final _tableSepRow = RegExp(r'^[ \t]*\|?(?:[ \t]*:?-+:?[ \t]*\|)+[ \t]*:?-+:?[ \t]*\|?[ \t]*$');
final _hrOnlyRow = RegExp(r'^[ \t]*(?:---+|\*\*\*+|___+)[ \t]*$');
final _orderedListStart = RegExp(r'^[ \t]*\d+[.)]\s');

/// 為一般相鄰非空行就地補上 Markdown 硬換行（行尾兩個空格），但表格列、清單項開頭、標題、分隔線與區塊前後不加。
void addMarkdownHardBreaks(List<String> lines) {
  if (lines.length < 2) return;
  final tableRows = List<bool>.filled(lines.length, false);
  for (var i = 0; i < lines.length; i++) {
    final t = lines[i].trim();
    if (t.startsWith('|') && t.endsWith('|') && t.length > 1) {
      tableRows[i] = true;
    } else if (_tableSepRow.hasMatch(t)) {
      tableRows[i] = true;
      if (i > 0 && lines[i - 1].contains('|')) tableRows[i - 1] = true;
      for (var j = i + 1; j < lines.length; j++) {
        final nt = lines[j].trim();
        if (nt.isEmpty || !nt.contains('|')) break;
        tableRows[j] = true;
      }
    }
  }

  for (var i = 0; i < lines.length - 1; i++) {
    final cur = lines[i];
    final next = lines[i + 1];
    if (cur.trim().isEmpty || next.trim().isEmpty) continue;
    if (tableRows[i] || tableRows[i + 1]) continue;
    if (cur.trimLeft().startsWith('#') || _hrOnlyRow.hasMatch(cur)) continue;
    if (_blockStartLine.hasMatch(next)) continue;
    if (_orderedListStart.hasMatch(next) && _orderedListStart.hasMatch(cur)) continue;
    if (!cur.endsWith('  ')) lines[i] = '$cur  ';
  }
}

/// 保留已帶真實換行的 Markdown（如需求步驟詳情的派工說明、審查說明與交付結果）中的段落單一換行：
/// 圍欄程式碼區塊（` ``` ` 與 ` ~~~ `）原樣保留不插入空白，其餘段落經共用 [addMarkdownHardBreaks] 補硬換行。
String preserveMarkdownSingleNewlines(String raw) {
  if (raw.isEmpty) return '';
  final input = raw.contains('\r') ? raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n') : raw;
  if (!input.contains('\n')) return input;

  String processProse(String segment) {
    if (!segment.contains('\n')) return segment;
    final lines = segment.split('\n');
    final adjusted = <String>[];
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (adjusted.isNotEmpty &&
          adjusted.last.trim().isNotEmpty &&
          !_orderedListStart.hasMatch(adjusted.last) &&
          RegExp(r'^[ \t]*\d+[.)]\s+\S').hasMatch(line) &&
          !RegExp(r'^[ \t]*1[.)]\s').hasMatch(line)) {
        adjusted.add('');
      }
      adjusted.add(line);
    }
    addMarkdownHardBreaks(adjusted);
    return adjusted.join('\n');
  }

  final out = StringBuffer();
  var cursor = 0;
  for (final match in _fenceBlock.allMatches(input)) {
    if (match.start > cursor) {
      out.write(processProse(input.substring(cursor, match.start)));
    }
    out.write(match.group(0)!);
    cursor = match.end;
  }
  if (cursor < input.length) {
    out.write(processProse(input.substring(cursor)));
  }
  return out.toString();
}

// 1. 一般進展通知（含角色說明更新條目）：標頭行後空一行再接「1. 」（舊版為單一換行「\n1. 」）。
final _newFormatGeneralNotice = RegExp(r'(?:^|\n)【(?:Tap-Code )?团队通知】[^\n]*\n\n1\. ');
// 2. 評價請求第一段：標頭行後空一行再接「成员「」（舊版為單一換行「\n成员「」）。
final _newFormatReviewFirst = RegExp(r'(?:^|\n)【(?:Tap-Code )?团队通知】用户请求评价成员[^\n]*\n\n成员「');
// 3. 評價請求續段：「（续）」後空一行（舊版為單一換行「（续）\n」）。
final _newFormatReviewCont = RegExp(r'(?:^|\n)【(?:Tap-Code )?团队通知】用户请求评价成员[^\n]*\n（续）\n\n');
// 4. 團隊看守通知：導語行後空一行再接「- 」（舊版為單一換行「\n- 」）。
final _newFormatWatchdog = RegExp(r'(?:^|\n)【(?:Tap-Code )?团队看守】\n[^\n]+\n\n- ');
// 5. 直接送達驗證結果：標頭行後空一行接程式碼圍欄（```／~~~）或「日志：」（舊版為單一換行直接接原文日誌；單行通過結果新舊一致）。
final _newFormatDirectVerify = RegExp(
  r'(?:^|\n)【(?:Tap-Code )?验证结果】[^\n]* · (?:通过|失败|已中断)(?: · 用时 \d+ 分钟)?\n\n(?:`{3,}|~{3,}|日志：)',
);

/// 依原文格式特徵判斷是否為後端已保留換行與縮排的新格式通知（含前方附帶團隊說明／角色說明時以 `\n\n` 串接的情況）。
/// 統籌頁僅載入最新 200 筆團隊事件，較早通知配對不到事件時仍可藉此跳過舊紀錄推測規則，避免改壞縮排程式碼區塊與清單結構。
bool isMarkdownNoticeText(String raw) {
  if (raw.isEmpty) return false;
  final normalized = raw.contains('\r') ? raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n') : raw;
  final folded = foldTeamZh(normalized);
  return _newFormatGeneralNotice.hasMatch(folded) ||
      _newFormatReviewFirst.hasMatch(folded) ||
      _newFormatReviewCont.hasMatch(folded) ||
      _newFormatWatchdog.hasMatch(folded) ||
      _newFormatDirectVerify.hasMatch(folded);
}

/// 整理團隊通知原文供 `MarkdownView` 渲染：
/// - 新格式（[markdown] 為 true，或未配對到事件但 [isMarkdownNoticeText] 命中後端新格式特徵）：直接回傳原文，不套任何推測規則；
/// - 舊紀錄：保留既有圍欄程式碼區塊（含清單內縮排圍欄），將無圍欄的驗證失敗日誌尾段包入程式碼圍欄，
///   還原單行結論中的表格、標題與清單，並確保多條進展編號行與「验收通过」獨立分段。
String formatNoticeMarkdown(String raw, {bool markdown = false}) {
  if (raw.isEmpty || markdown || isMarkdownNoticeText(raw)) return raw;
  final normalized = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trimRight();
  if (normalized.isEmpty) return '';

  // 驗證結果直接送達（含前面附帶團隊說明的情況）：將多行日誌尾段包入程式碼圍欄，保留錯誤指標縮排。
  final folded = FoldedTeamText(normalized);
  final dividerMatch = RegExp(r'以下是用户的消息：').firstMatch(folded.text);
  if (dividerMatch != null) {
    final after = folded.sliceOrigin(dividerMatch.end).trimLeft();
    if (_directVerifyHeader.hasMatch(foldTeamZh(after.split('\n').first.trim()))) {
      final before = folded.sliceOrigin(0, dividerMatch.end).trimRight();
      return '${_formatGeneralNotice(before)}\n\n${_formatVerifyBlock(after)}';
    }
  }
  if (_directVerifyHeader.hasMatch(foldTeamZh(normalized.split('\n').first.trim()))) {
    return _formatVerifyBlock(normalized);
  }
  return _formatGeneralNotice(normalized);
}

String _formatVerifyBlock(String block) {
  final lines = block.split('\n');
  if (lines.length <= 1) return block;
  final head = lines.first.trimRight();
  final tailTrimmed = lines.last.trimLeft();
  final hasLogPath = foldTeamZh(tailTrimmed).startsWith('日志：');
  final bodyLines = hasLogPath ? lines.sublist(1, lines.length - 1) : lines.sublist(1);
  final body = bodyLines.join('\n').trimRight();
  if (body.isEmpty) {
    return hasLogPath ? '$head\n\n${lines.last.trim()}' : head;
  }

  // 若尾段整體已經是一個完整的程式碼圍欄，不再重複包覆；否則使用比內容最長反引號串更長的圍欄。
  final wholeFence = _fenceBlock.firstMatch(body.trim());
  if (wholeFence != null && wholeFence.start == 0 && wholeFence.end == body.trim().length) {
    return hasLogPath ? '$head\n\n${body.trim()}\n\n${lines.last.trim()}' : '$head\n\n${body.trim()}';
  }
  var maxTicks = 3;
  for (final m in RegExp(r'`+').allMatches(body)) {
    final len = m.end - m.start;
    if (len > maxTicks) maxTicks = len;
  }
  final fence = '`' * math.max(4, maxTicks + 1);
  final out = StringBuffer('$head\n\n$fence\n$body\n$fence');
  if (hasLogPath) {
    out.write('\n\n${lines.last.trim()}');
  }
  return out.toString();
}

String _formatGeneralNotice(String input) {
  // 切開既有的圍欄程式碼區塊（_fenceBlock 不開 multiLine，完整保護整個多行區塊）。
  final out = <String>[];
  var cursor = 0;
  for (final match in _fenceBlock.allMatches(input)) {
    if (match.start > cursor) {
      final before = input.substring(cursor, match.start);
      if (before.trim().isNotEmpty) out.add(_formatProseChunk(before));
    }
    final fullFence = match.group(0)!;
    out.add(fullFence.startsWith('\n') ? fullFence.substring(1) : fullFence);
    cursor = match.end;
  }
  if (cursor < input.length) {
    final tail = input.substring(cursor);
    if (tail.trim().isNotEmpty) out.add(_formatProseChunk(tail));
  }
  return out.join('\n\n');
}

String _formatProseChunk(String chunk) {
  var safe = chunk.replaceAll('\uE000', '').replaceAll('\uE001', '');
  final codeSpans = <String>[];
  safe = _replaceInlineCodeSpans(safe, (content) {
    final idx = codeSpans.length;
    final wrapped = content.contains('`') ? '`` $content ``' : '`$content`';
    codeSpans.add(wrapped);
    return '\uE000C$idx\uE001';
  }, stripTruncatedTail: false);

  // 若整則團隊通知因終端未開括號貼上而被壓成單行，先還原外層結構換行（照折疊文字定位，保留原文）。
  if (!safe.contains('\n')) {
    final foldedSafe = FoldedTeamText(safe);
    if (foldedSafe.text.contains('【Tap-Code 团队通知】') || foldedSafe.text.contains('【团队通知】')) {
      final edits = <(int, int, String)>[];
      void collect(RegExp pattern, String replacement) {
        for (final m in pattern.allMatches(foldedSafe.text)) {
          edits.add((foldedSafe.originIndex(m.start), foldedSafe.originIndex(m.end), replacement));
        }
      }

      collect(RegExp(r'\s+(?=\d+\.\s+(?:「|成员「|\[验证结果\]|用户))'), '\n');
      collect(RegExp(r'\s{2,}(?=验收通过：)'), '\n   ');
      collect(RegExp(r'\s+(?=接下来：|（另有 \d+ 条)'), '\n');
      if (edits.isNotEmpty) {
        edits.sort((a, b) => a.$1.compareTo(b.$1));
        final buf = StringBuffer();
        var cursor = 0;
        for (final (start, end, rep) in edits) {
          if (start < cursor) continue;
          buf.write(safe.substring(cursor, start));
          buf.write(rep);
          cursor = end;
        }
        buf.write(safe.substring(cursor));
        safe = buf.toString();
      }
    }
  }

  // 逐行展開被後端壓成單行的表格、標題與結論內清單。
  final expandedLines = <String>[];
  for (final rawLine in safe.split('\n')) {
    expandedLines.addAll(_expandFlattenedBlocks(rawLine));
  }

  final result = <String>[];
  bool isTableRow(String line) {
    final t = line.trim();
    return t.startsWith('|') && t.endsWith('|') && t.length > 1;
  }

  // 追蹤目前編號進展項（1. …、2. …）之後是否已展開出額外區塊行：
  // 若已展開成標題、表格或清單，「验收通过：」不縮排，避免掛進最後一個清單項；單行短結論則維持縮排對齊。
  var inNoticeEntry = false;
  var entryExpanded = false;

  for (var i = 0; i < expandedLines.length; i++) {
    final line = expandedLines[i].trimRight();
    final trimmed = line.trim();
    if (trimmed.isEmpty) {
      if (result.isNotEmpty && result.last.isNotEmpty) {
        result.add('');
        if (inNoticeEntry) entryExpanded = true;
      }
      continue;
    }
    final foldedTrimmed = foldTeamZh(trimmed);
    if (_noticeEntryLine.hasMatch(foldedTrimmed)) {
      if (result.isNotEmpty && result.last.isNotEmpty) result.add('');
      result.add(line);
      inNoticeEntry = true;
      entryExpanded = false;
      continue;
    }
    if (RegExp(r'^\s*验收通过：').hasMatch(foldedTrimmed)) {
      if (result.isNotEmpty && result.last.isNotEmpty) result.add('');
      result.add(inNoticeEntry && !entryExpanded ? '   $trimmed' : trimmed);
      entryExpanded = true;
      continue;
    }
    if (_sectionBreakLine.hasMatch(foldedTrimmed)) {
      if (result.isNotEmpty && result.last.isNotEmpty) result.add('');
      result.add(line);
      inNoticeEntry = false;
      entryExpanded = false;
      continue;
    }
    if (isTableRow(line)) {
      if (result.isNotEmpty && result.last.isNotEmpty && !isTableRow(result.last)) {
        result.add('');
      }
      result.add(trimmed);
      if (inNoticeEntry) entryExpanded = true;
      continue;
    }
    if (trimmed.startsWith('#') || RegExp(r'^(?:---+|___+|\*\*\*+)$').hasMatch(trimmed)) {
      if (result.isNotEmpty && result.last.isNotEmpty) result.add('');
      result.add(trimmed);
      result.add('');
      if (inNoticeEntry) entryExpanded = true;
      continue;
    }
    if (result.isNotEmpty && result.last.isNotEmpty) {
      if (isTableRow(result.last)) {
        result.add('');
      } else if (RegExp(r'^[ \t]*\d+[.)]\s+\S').hasMatch(line) && !RegExp(r'^[ \t]*\d+[.)]\s').hasMatch(result.last)) {
        // CommonMark 中 2. 起算的有序清單無法打斷段落，補空行避免併入上一段。
        result.add('');
      }
    }
    result.add(line);
    if (inNoticeEntry) entryExpanded = true;
  }

  // 為一般相鄰非空行補上 Markdown 硬換行（兩個空格），但表格列、清單項開頭與區塊前後不加。
  addMarkdownHardBreaks(result);

  final joined = result.join('\n').trim();
  return joined.replaceAllMapped(_codeSlotPattern, (m) => codeSpans[int.parse(m.group(1)!)]);
}

List<String> _expandFlattenedBlocks(String line) {
  final trimmed = line.trim();
  if (trimmed.isEmpty) return const [''];
  if (_pureTableSepLine.hasMatch(trimmed) ||
      (trimmed.startsWith('|') && trimmed.endsWith('|') && !_inlineTableSep.hasMatch(trimmed))) {
    return [line];
  }

  // 1. 還原單行中的 GFM 表格（依分隔列的欄數切開表頭列、分隔列與每一筆資料列）。
  final sepMatch = _inlineTableSep.firstMatch(line);
  if (sepMatch != null) {
    final unfolded = _unfoldInlineTable(line, sepMatch);
    if (unfolded != null) {
      return [for (final sub in unfolded) ..._expandHeadingsAndLists(sub)];
    }
  }
  return _expandHeadingsAndLists(line);
}

/// 定位單行壓扁 GFM 表格在 `line` 中的起訖範圍 `(headerStart, tableEnd)`。
(int, int)? _locateInlineTableBounds(String line, RegExpMatch sepMatch) {
  final sepText = sepMatch.group(0)!;
  final cols = sepText.split('|').length - 2;
  if (cols < 1) return null;

  final before = line.substring(0, sepMatch.start).trimRight();
  final pipePositions = <int>[];
  for (var i = before.length - 1; i >= 0; i--) {
    if (before.codeUnitAt(i) == 0x7C) {
      pipePositions.add(i);
      if (pipePositions.length == cols + 1) break;
    }
  }
  if (pipePositions.length < cols + 1) return null;
  final headerStart = pipePositions.last;

  final after = line.substring(sepMatch.end);
  var pos = 0;
  var rowCount = 0;
  while (pos < after.length) {
    var nextStart = pos;
    while (nextStart < after.length && after[nextStart] == ' ') {
      nextStart++;
    }
    if (nextStart >= after.length || after.codeUnitAt(nextStart) != 0x7C) break;
    var pipes = 0;
    var rowEnd = -1;
    for (var j = nextStart; j < after.length; j++) {
      if (after.codeUnitAt(j) == 0x7C) {
        pipes++;
        if (pipes == cols + 1) {
          rowEnd = j + 1;
          break;
        }
      }
    }
    if (rowEnd < 0) break;
    rowCount++;
    pos = rowEnd;
  }
  if (rowCount == 0) return null;
  return (headerStart, sepMatch.end + pos);
}

List<String>? _unfoldInlineTable(String line, RegExpMatch sepMatch) {
  final bounds = _locateInlineTableBounds(line, sepMatch);
  if (bounds == null) return null;
  final sepText = sepMatch.group(0)!;
  final cols = sepText.split('|').length - 2;
  final prefix = line.substring(0, bounds.$1).trimRight();
  final headerRow = line.substring(bounds.$1, sepMatch.start).trim();
  final dataSegment = line.substring(sepMatch.end, bounds.$2);
  final suffix = line.substring(bounds.$2).trim();

  final dataRows = <String>[];
  var pos = 0;
  while (pos < dataSegment.length) {
    var nextStart = pos;
    while (nextStart < dataSegment.length && dataSegment[nextStart] == ' ') {
      nextStart++;
    }
    if (nextStart >= dataSegment.length) break;
    var pipes = 0;
    var rowEnd = -1;
    for (var j = nextStart; j < dataSegment.length; j++) {
      if (dataSegment.codeUnitAt(j) == 0x7C) {
        pipes++;
        if (pipes == cols + 1) {
          rowEnd = j + 1;
          break;
        }
      }
    }
    if (rowEnd < 0) break;
    dataRows.add(dataSegment.substring(nextStart, rowEnd).trim());
    pos = rowEnd;
  }

  final out = <String>[];
  if (prefix.isNotEmpty) out.add(prefix);
  out.add('');
  out.add(headerRow);
  out.add(sepText.trim());
  out.addAll(dataRows);
  out.add('');
  if (suffix.isNotEmpty) out.addAll(_expandSummaryBody(suffix, forceHeadingSplit: true));
  return out;
}

List<String> _expandHeadingsAndLists(String line) {
  final t = line.trim();
  if (t.isEmpty || (t.startsWith('|') && t.endsWith('|'))) return [line];

  final foldedLine = FoldedTeamText(line);
  final markerMatch = RegExp(r'(最新结论：|结论：|受阻：)').firstMatch(foldedLine.text);
  if (markerMatch == null) {
    if (t.startsWith('#')) return _splitInlineHeadingAndContent(t, forceWordSplit: false);
    return [line];
  }

  final splitEnd = foldedLine.originIndex(markerMatch.end);
  final head = line.substring(0, splitEnd);
  final body = line.substring(splitEnd).trim();
  if (body.isEmpty) return [line];

  final bodyLines = _expandSummaryBody(body, forceHeadingSplit: true);
  if (bodyLines.length == 1 && !_blockStartLine.hasMatch(bodyLines.first)) {
    return ['$head${bodyLines.first}'];
  }
  final first = bodyLines.first.trim();
  if (_blockStartLine.hasMatch(first) || RegExp(r'^[ \t]*\d+[.)]\s').hasMatch(first)) {
    return [head, '', ...bodyLines];
  }
  return ['$head${bodyLines.first}', ...bodyLines.skip(1)];
}

List<String> _expandSummaryBody(String body, {required bool forceHeadingSplit}) {
  var work = body;
  work = work.replaceAllMapped(RegExp(r'(?:^|\s)---+(?=\s|$)'), (_) => '\n---\n');
  work = work.replaceAllMapped(RegExp(r'(?:^|(?<=\S)\s+)(#{1,6}\s+)'), (m) => '\n${m.group(1)!}');

  final out = <String>[];
  for (final rawSeg in work.split('\n')) {
    final st = rawSeg.trim();
    if (st.isEmpty) continue;
    if (st.startsWith('#')) {
      out.addAll(_splitInlineHeadingAndContent(st, forceWordSplit: forceHeadingSplit));
    } else {
      out.addAll(_splitInlineLists(st));
    }
  }
  return out.isEmpty ? [body] : out;
}

List<String> _splitInlineHeadingAndContent(String headingLine, {required bool forceWordSplit}) {
  final m = RegExp(r'^(#{1,6})\s+([\s\S]+)$').firstMatch(headingLine);
  if (m == null) return [headingLine];
  final hashes = m.group(1)!;
  final body = m.group(2)!.trim();
  final split = _splitCollapsedHeading(body, forceWordSplit: forceWordSplit);
  if (split != null) {
    return ['$hashes ${split.$1}', '', ..._splitInlineLists(split.$2)];
  }
  // 若來自壓扁結論但標題詞含空白而無法安全切詞，改為一般段落避免整句長文變成大字標題。
  if (forceWordSplit && (body.length > 28 || RegExp(r'[。；！？]').hasMatch(body))) {
    return _splitInlineLists(body);
  }
  return [headingLine];
}

List<String> _splitInlineLists(String seg) {
  var work = seg;
  // 有序清單：開頭為「1. 」或句末標點後接「1. … 2. …」。
  final hasOrderedPair = RegExp(r'(?:^|[。；：！？.!?:）)】]\s*)1\.\s+\S[\s\S]*\s+2\.\s+\S').hasMatch(work);
  if (hasOrderedPair) {
    work = work.replaceAllMapped(RegExp(r'(?<=[。；：！？.!?:）)】])\s*(?=1\.\s+\S)'), (_) => '\n\n');
    work = work.replaceAllMapped(RegExp(r'(?<=\S)\s+(?=\d{1,2}\.\s+\S)'), (_) => '\n');
  }

  // 無序清單：排除數字範圍（如 1 - 2 天），只在真實清單標記處切行。
  final bulletPositions = <(int, int)>[];
  for (final m in RegExp(r'\s+-\s+(?=\S)').allMatches(work)) {
    final prevIdx = m.start - 1;
    final nextIdx = m.end;
    final prevIsDigit = prevIdx >= 0 && _isAsciiDigit(work.codeUnitAt(prevIdx));
    final nextIsDigit = nextIdx < work.length && _isAsciiDigit(work.codeUnitAt(nextIdx));
    if (prevIsDigit && nextIsDigit) continue;
    bulletPositions.add((m.start, m.end));
  }
  final startsWithBullet = RegExp(r'^[-*+]\s+\S').hasMatch(work.trimLeft());
  if (bulletPositions.length >= 2 || (startsWithBullet && bulletPositions.isNotEmpty)) {
    final buf = StringBuffer();
    var cursor = 0;
    var firstReplaced = startsWithBullet;
    for (final pos in bulletPositions) {
      buf.write(work.substring(cursor, pos.$1));
      if (!firstReplaced) {
        firstReplaced = true;
        buf.write('\n\n- ');
      } else {
        buf.write('\n- ');
      }
      cursor = pos.$2;
    }
    buf.write(work.substring(cursor));
    work = buf.toString();
  }
  return work.split('\n');
}

/// 展開單個附帶段落（团队规则／角色说明／团队说明等）時整理 Markdown：
/// - 原本已保留換行（`contains('\n')`）時直接沿用原文，不改寫任何多行排版；
/// - 若 CLI 寫入紀錄時將整段壓扁成單行，只還原條列（`- ` 與 `1. 2.`），不做標題或分隔線轉換，
///   且無序清單要求整段以 `- ` 開頭或 ` - ` 前為句末標點／冒號，避免誤拆一般含破折號或 `#`、`---` 的句子。
String formatTeamSectionMarkdown(String raw) {
  final text = raw.replaceAll('\r\n', '\n').trim();
  if (text.isEmpty || text.contains('\n')) return text;
  return _unfoldSectionLists(text);
}

final _sectionListPunct = RegExp(r'[。；：！？.!?:）)】]$');

String _unfoldSectionLists(String seg) {
  var work = seg;
  // 有序清單：行首或句末標點／冒號後接「1. … 2. …」，避免誤拆「版本 1. 2 已发布」。
  final hasOrderedPair = RegExp(r'(?:^|[。；：！？.!?:）)】]\s*)1\.\s+\S[\s\S]*\s+2\.\s+\S').hasMatch(work);
  if (hasOrderedPair) {
    work = work.replaceAllMapped(RegExp(r'(?<=[。；：！？.!?:）)】])[ \t]*(?=1\.\s+\S)'), (_) => '\n\n');
    work = work.replaceAllMapped(RegExp(r'(?<=\S)[ \t]+(?=\d{1,2}\.\s+\S)'), (_) => '\n');
  }

  // 無序清單：排除數字範圍（如 1 - 2 天），且要求整段以 `- ` 開頭，或至少有 2 處位於句末標點／冒號後的 ` - `。
  final startsWithBullet = RegExp(r'^-\s+\S').hasMatch(work.trimLeft());
  final allBullets = <(int, int, bool)>[];
  var punctBulletCount = 0;
  for (final m in RegExp(r'\s+-\s+(?=\S)').allMatches(work)) {
    final prevIdx = m.start - 1;
    final nextIdx = m.end;
    final prevIsDigit = prevIdx >= 0 && _isAsciiDigit(work.codeUnitAt(prevIdx));
    final nextIsDigit = nextIdx < work.length && _isAsciiDigit(work.codeUnitAt(nextIdx));
    if (prevIsDigit && nextIsDigit) continue;
    final afterPunct = prevIdx >= 0 && _sectionListPunct.hasMatch(work.substring(0, m.start));
    if (afterPunct) punctBulletCount++;
    allBullets.add((m.start, m.end, afterPunct));
  }

  if (startsWithBullet && allBullets.isNotEmpty) {
    final onlyPunct = punctBulletCount >= 1;
    final buf = StringBuffer();
    var cursor = 0;
    for (final (start, end, afterPunct) in allBullets) {
      if (onlyPunct && !afterPunct) continue;
      buf.write(work.substring(cursor, start));
      buf.write('\n- ');
      cursor = end;
    }
    buf.write(work.substring(cursor));
    return buf.toString();
  }

  if (punctBulletCount >= 2) {
    final buf = StringBuffer();
    var cursor = 0;
    var firstReplaced = false;
    for (final (start, end, afterPunct) in allBullets) {
      if (!afterPunct) continue;
      buf.write(work.substring(cursor, start));
      if (!firstReplaced) {
        firstReplaced = true;
        buf.write('\n\n- ');
      } else {
        buf.write('\n- ');
      }
      cursor = end;
    }
    buf.write(work.substring(cursor));
    return buf.toString();
  }
  return work;
}
