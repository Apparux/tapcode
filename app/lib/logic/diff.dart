// git 的 unified diff 拆成區塊、逐行標上行號、排成左右對照。對應 web/src/diff.ts；測試在 test/logic/diff_test.dart
// （搬自 diff.test.ts）。
import 'transcript.dart' show Hunk;

final _head = RegExp(r'^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@');
final _binary = RegExp(r'^Binary files .* differ$');

/// git 的 unified diff 文字拆成區塊；二進位檔沒有區塊，只標 binary。
({List<Hunk> hunks, bool binary}) parseUnifiedDiff(String text) {
  final hunks = <Hunk>[];
  Hunk? current;
  var binary = false;
  for (final line in text.split('\n')) {
    final head = _head.firstMatch(line);
    if (head != null) {
      current = Hunk(
        oldStart: int.parse(head[1]!),
        oldLines: head[2] == null ? 1 : int.parse(head[2]!),
        newStart: int.parse(head[3]!),
        newLines: head[4] == null ? 1 : int.parse(head[4]!),
        lines: [],
      );
      hunks.add(current);
      continue;
    }
    if (_binary.hasMatch(line)) binary = true;
    if (current == null) continue;
    // 「\ No newline at end of file」不是內容。
    if (line.startsWith('\\')) continue;
    if (line.startsWith('+') || line.startsWith('-') || line.startsWith(' ')) {
      current.lines.add(line);
    } else if (line.isEmpty) {
      current.lines.add(' ');
    }
  }
  // 最後一行換行造成的空行不算。
  for (final hunk in hunks) {
    while (hunk.lines.isNotEmpty && hunk.lines.last == ' ') {
      final counted =
          hunk.lines.where((entry) => !entry.startsWith('+')).length > hunk.oldLines ||
          hunk.lines.where((entry) => !entry.startsWith('-')).length > hunk.newLines;
      if (!counted) break;
      hunk.lines.removeLast();
    }
  }
  return (hunks: hunks, binary: binary);
}

/// diff 裡的一行：在哪個區塊第幾行（評論照它掛）、加減記號、行號與內容。
class DiffRow {
  const DiffRow({required this.key, required this.sign, required this.number, required this.code});

  /// 「第幾個區塊:第幾行」，同一份 diff 裡不重複。
  final String key;

  /// '+'、'-' 或 ' '。
  final String sign;

  /// 刪掉的行是改動前的行號，其他是改動後的。
  final int number;

  /// 內容（不含記號）。
  final String code;
}

/// 一個區塊逐行標上行號：刪掉的行用舊檔的行號，新增與沒變的行用新檔的。
List<DiffRow> hunkRows(Hunk hunk, int index) {
  var oldLine = hunk.oldStart;
  var newLine = hunk.newStart;
  return [
    for (final (row, line) in hunk.lines.indexed)
      () {
        final sign = line.startsWith('+') || line.startsWith('-') ? line[0] : ' ';
        int number;
        if (sign == '-') {
          number = oldLine++;
        } else if (sign == '+') {
          number = newLine++;
        } else {
          number = newLine++;
          oldLine++;
        }
        return DiffRow(key: '$index:$row', sign: sign, number: number, code: line.isEmpty ? '' : line.substring(1));
      }(),
  ];
}

/// 並排的一邊：那一行，與它在這一邊的行號（左邊是改動前、右邊是改動後）。
typedef SplitSide = ({DiffRow row, int number});

/// 並排的一列：左邊改動前、右邊改動後；只有一邊有東西時另一邊是 null。
typedef SplitRow = ({SplitSide? left, SplitSide? right});

/// 一個區塊排成左右對照：沒變的行兩邊都有；連續的刪除與新增一列對一列配起來（第一個刪掉的對第一個新加的），多出來的那邊
/// 留空。
List<SplitRow> splitRows(Hunk hunk, int index) {
  final rows = hunkRows(hunk, index);
  final out = <SplitRow>[];
  var oldLine = hunk.oldStart;
  var removed = <SplitSide>[];
  var added = <SplitSide>[];
  void flush() {
    final count = removed.length > added.length ? removed.length : added.length;
    for (var at = 0; at < count; at++) {
      out.add((left: at < removed.length ? removed[at] : null, right: at < added.length ? added[at] : null));
    }
    removed = [];
    added = [];
  }

  for (final row in rows) {
    if (row.sign == '-') {
      removed.add((row: row, number: row.number));
      oldLine++;
    } else if (row.sign == '+') {
      added.add((row: row, number: row.number));
    } else {
      flush();
      out.add((left: (row: row, number: oldLine++), right: (row: row, number: row.number)));
    }
  }
  flush();
  return out;
}
