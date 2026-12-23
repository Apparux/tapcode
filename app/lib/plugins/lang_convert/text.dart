// 把轉換套用到草稿：反引號裡的程式碼不轉、只轉選取的那一段、轉換後選取範圍跟著移，以及同步預覽（跟實際轉換逐字相同，
// 另外標出可以換寫法的詞）。搬自 plugins/default/lang-convert/src/zhtw/text.ts（語言轉換插件的 Dart 版）。
import 'dart:math' as math;
import 'dart:typed_data';

import 'engine.dart';
import 'punctuation.dart';

final _han = RegExp(r'\p{Script=Han}', unicode: true);

/// 草稿裡有沒有漢字：沒有就沒什麼可轉。
bool hasHan(String text) => _han.hasMatch(text);

/// 斜杠命令（/compact 這類）原樣交給 CLI，傳送前不自動轉換。
bool isSlashCommand(String text) => text.trimLeft().startsWith('/');

/// 檔案引用：`@` 開頭的（Claude Code 的 @路徑）與上傳的檔案（`.tap-code/uploads/…` 或 `.tap-code\uploads\…`，Codex 照原樣放路徑），到空白為止。
final _fileRef = RegExp(r'@\S+|\.tap-code[\\/]uploads[\\/]\S*');

/// 標出不轉的字元（1）：反引號包住的程式碼與檔案引用。以 ``` 開頭的行切換圍欄區塊（圍欄行本身也不轉）；區塊外，同一行
/// 裡成對的反引號（長度相同）之間是行內程式碼。沒有配對的反引號照一般文字處理。檔案引用的路徑轉了就找不到檔案（圖片
/// 例如圖片標注檔名「…-标注.jpg」不可轉成「標註」）；預設插件的 `plugins/default/lang-convert/src/zhtw/text.ts` 的
/// `codeMask` 照同一條規則跳過。
Uint8List codeMask(String text) {
  final mask = Uint8List(text.length);
  var inFence = false;
  var lineStart = 0;
  for (final line in text.split('\n')) {
    final lineEnd = lineStart + line.length;
    if (line.trimLeft().startsWith('```')) {
      mask.fillRange(lineStart, lineEnd, 1);
      inFence = !inFence;
    } else if (inFence) {
      mask.fillRange(lineStart, lineEnd, 1);
    } else {
      var i = 0;
      while (i < line.length) {
        if (line[i] != '`') {
          i++;
          continue;
        }
        var j = i;
        while (j < line.length && line[j] == '`') {
          j++;
        }
        final close = line.indexOf(line.substring(i, j), j);
        if (close == -1) {
          i = j;
          continue;
        }
        final end = close + (j - i);
        mask.fillRange(lineStart + i, lineStart + end, 1);
        i = end;
      }
    }
    lineStart = lineEnd + 1;
  }
  for (final match in _fileRef.allMatches(text)) {
    mask.fillRange(match.start, match.end, 1);
  }
  return mask;
}

/// 草稿的一段：要轉的文字（[convert]）、原樣的程式碼，或換行（[text] 是 null）。
typedef DraftSegment = ({String? text, bool convert});

/// 草稿依序切成段，切法與 [convertDraft] 相同。
List<DraftSegment> draftSegments(String draft) {
  final mask = codeMask(draft);
  final segments = <DraftSegment>[];
  for (var i = 0; i < draft.length;) {
    if (draft[i] == '\n') {
      segments.add((text: null, convert: false));
      i++;
      continue;
    }
    final convert = mask[i] == 0;
    var end = i;
    while (end < draft.length && draft[end] != '\n' && (mask[end] == 0) == convert) {
      end++;
    }
    segments.add((text: draft.substring(i, end), convert: convert));
    i = end;
  }
  return segments;
}

/// 一處替換：原文的 [from, to) 換成 text。
typedef DraftEdit = ({int from, int to, String text});

/// 轉換結果：[edits] 依位置排序、互不重疊；沒有任何字被換掉時是空的。
typedef DraftConversion = ({String text, List<DraftEdit> edits});

typedef TextRange = ({int start, int end});

/// 逐字比對的上限（中間不同的部分，前後字數相乘）；超過就只去掉頭尾相同的部分。
const _diffLimit = 250000;

/// 每個字（code point）在字串裡的 UTF-16 位置，最後多一個總長。
List<int> _unitOffsets(List<String> chars) {
  final offsets = [0];
  for (final ch in chars) {
    offsets.add(offsets.last + ch.length);
  }
  return offsets;
}

/// 一段文字轉換前後實際不同的地方（位置從 base 起算）。先去掉頭尾相同的字；中間字數一樣就逐字對照（簡轉繁大多一字對
/// 一字），不一樣（「U盘」→「隨身碟」）就用最長共同子序列找出沒變的字。
List<DraftEdit> _diff(String original, String converted, int base) {
  final a = codePoints(original);
  final b = codePoints(converted);
  var head = 0;
  while (head < a.length && head < b.length && a[head] == b[head]) {
    head++;
  }
  var tail = 0;
  while (tail < a.length - head && tail < b.length - head && a[a.length - 1 - tail] == b[b.length - 1 - tail]) {
    tail++;
  }
  final n = a.length - head - tail;
  final m = b.length - head - tail;

  final kept = <(int, int)>[];
  if (n == m) {
    for (var k = 0; k < n; k++) {
      if (a[head + k] == b[head + k]) kept.add((k, k));
    }
  } else if (n * m <= _diffLimit) {
    final width = m + 1;
    final lcs = Uint16List((n + 1) * width);
    for (var i = n - 1; i >= 0; i--) {
      for (var j = m - 1; j >= 0; j--) {
        lcs[i * width + j] = a[head + i] == b[head + j]
            ? lcs[(i + 1) * width + j + 1] + 1
            : math.max(lcs[(i + 1) * width + j], lcs[i * width + j + 1]);
      }
    }
    for (var i = 0, j = 0; i < n && j < m;) {
      if (a[head + i] == b[head + j]) {
        kept.add((i, j));
        i++;
        j++;
      } else if (lcs[(i + 1) * width + j] >= lcs[i * width + j + 1]) {
        i++;
      } else {
        j++;
      }
    }
  }

  final unitsA = _unitOffsets(a);
  final unitsB = _unitOffsets(b);
  final edits = <DraftEdit>[];
  var i = 0;
  var j = 0;
  for (final (nextI, nextJ) in [...kept, (n, m)]) {
    if (nextI > i || nextJ > j) {
      edits.add((
        from: base + unitsA[head + i],
        to: base + unitsA[head + nextI],
        text: converted.substring(unitsB[head + j], unitsB[head + nextJ]),
      ));
    }
    i = nextI + 1;
    j = nextJ + 1;
  }
  return edits;
}

/// 轉換草稿。[selection] 是選取範圍；沒給或只是游標時轉整則草稿。[convert] 是一段文字的轉換（見 load.dart 的
/// draftConverter）。
DraftConversion convertDraft(String draft, String Function(String text) convert, [TextRange? selection]) {
  final mask = codeMask(draft);
  final range = selection != null && selection.start != selection.end ? selection : null;
  bool convertible(int k) => draft[k] != '\n' && mask[k] == 0 && (range == null || (k >= range.start && k < range.end));

  final edits = <DraftEdit>[];
  for (var i = 0; i < draft.length;) {
    if (!convertible(i)) {
      i++;
      continue;
    }
    var j = i;
    while (j < draft.length && convertible(j)) {
      j++;
    }
    final original = draft.substring(i, j);
    final converted = convert(original);
    if (converted != original) edits.addAll(_diff(original, converted, i));
    i = j;
  }

  if (edits.isEmpty) return (text: draft, edits: edits);
  final text = StringBuffer();
  var last = 0;
  for (final edit in edits) {
    text
      ..write(draft.substring(last, edit.from))
      ..write(edit.text);
    last = edit.to;
  }
  text.write(draft.substring(last));
  return (text: text.toString(), edits: edits);
}

/// 轉換前的位置在轉換後落在哪裡。落在被換掉的字中間時，[assoc] < 0 靠到新字之前、否則之後；剛好在換掉的範圍邊上時
/// 留在原來那一側。
int mapOffset(List<DraftEdit> edits, int offset, [int assoc = 1]) {
  var delta = 0;
  for (final (:from, :to, :text) in edits) {
    if (offset < from) break;
    if (offset > to) {
      delta += text.length - (to - from);
      continue;
    }
    final side = from == to
        ? assoc
        : offset == from
        ? -1
        : offset == to
        ? 1
        : assoc;
    return from + delta + (side < 0 ? 0 : text.length);
  }
  return offset + delta;
}

/// 轉換後的選取範圍：選取的仍選著轉換後的那段；只有游標時，游標停在原來那個字之後。
TextRange mapSelection(List<DraftEdit> edits, TextRange selection) {
  if (selection.start == selection.end) {
    final at = mapOffset(edits, selection.start, 1);
    return (start: at, end: at);
  }
  return (start: mapOffset(edits, selection.start, -1), end: mapOffset(edits, selection.end, 1));
}

enum PreviewKind { text, code, choice, lineBreak }

/// 預覽的一段：一般的字、原樣的程式碼、可以換寫法的詞（[piece]），或換行。
class PreviewNode {
  const PreviewNode(this.kind, [this.text = '', this.piece]);

  final PreviewKind kind;
  final String text;
  final Piece? piece;
}

/// 預覽的純文字（換行還原成 \n）：跟草稿一模一樣就是不用轉。
String previewText(List<PreviewNode> nodes) =>
    nodes.map((node) => node.kind == PreviewKind.lineBreak ? '\n' : node.text).join();

/// 同步預覽：[converted] 是引擎換掉了字或詞，也就是草稿裡有要轉的簡體（只換標點不算）。
typedef DraftPreview = ({List<PreviewNode> nodes, bool converted});

/// joined（標點轉換前）每個位置在 final（標點轉換後）裡的位置。標點轉換只換標點、偶爾刪掉全形標點後面的一個半形空格，
/// 所以逐字對得起來。
List<int> _alignPunctuation(String joined, String converted) {
  final map = List<int>.filled(joined.length + 1, 0);
  var j = 0;
  for (var i = 0; i < joined.length; i++) {
    map[i] = j;
    if (j < converted.length && joined[i] == converted[j]) {
      j++;
    } else if (joined[i] == ' ') {
      // 被刪掉的空格。
      continue;
    } else {
      // 被換掉的標點。
      j++;
    }
  }
  map[joined.length] = converted.length;
  return map;
}

/// 草稿轉成繁體後的樣子，給同步預覽用：跟 [convertDraft]（整則、同樣的 options）的結果逐字相同，另外標出引擎拿不準、
/// 或有別的說法、可以點選換寫法的地方（choice）。[punctuate] 是轉換後的標點（預設換成臺灣的全形標點）。
DraftPreview buildPreview(
  ZhTwEngine zh,
  String draft,
  ConvertOptions options, [
  String Function(String text) punctuate = taiwanPunctuation,
]) {
  final nodes = <PreviewNode>[];
  var converted = false;
  for (final segment in draftSegments(draft)) {
    final text = segment.text;
    if (text == null) {
      nodes.add(const PreviewNode(PreviewKind.lineBreak));
      continue;
    }
    if (!segment.convert) {
      nodes.add(PreviewNode(PreviewKind.code, text));
      continue;
    }
    final pieces = zh.pieces(text, options);
    if (pieces.any((piece) => piece.text != piece.source)) converted = true;
    final joined = pieces.map((piece) => piece.text).join();
    final result = punctuate(joined);
    final map = _alignPunctuation(joined, result);
    var offset = 0;
    var cursor = 0;
    for (final piece in pieces) {
      final start = map[offset];
      final end = map[offset + piece.text.length];
      offset += piece.text.length;
      if (piece.options == null) continue;
      if (start > cursor) nodes.add(PreviewNode(PreviewKind.text, result.substring(cursor, start)));
      nodes.add(PreviewNode(PreviewKind.choice, result.substring(start, end), piece));
      cursor = end;
    }
    if (cursor < result.length) nodes.add(PreviewNode(PreviewKind.text, result.substring(cursor)));
  }
  return (nodes: nodes, converted: converted);
}
