// 搬自 web/src/diff.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/diff.dart';
import 'package:tap_code/logic/transcript.dart' show Hunk;

void main() {
  group('parseUnifiedDiff', () {
    test('splits git output into hunks with line numbers', () {
      final text = [
        'diff --git a/a.txt b/a.txt',
        'index 1..2 100644',
        '--- a/a.txt',
        '+++ b/a.txt',
        '@@ -1,2 +1,2 @@',
        ' one',
        '-two',
        '+three',
        '@@ -10 +10,2 @@ fn main',
        '-x',
        '+y',
        '+z',
        r'\ No newline at end of file',
        '',
      ].join('\n');
      final parsed = parseUnifiedDiff(text);
      expect(parsed.binary, isFalse);
      expect(
        [for (final hunk in parsed.hunks) (hunk.oldStart, hunk.oldLines, hunk.newStart, hunk.newLines)],
        [(1, 2, 1, 2), (10, 1, 10, 2)],
      );
      expect(parsed.hunks[0].lines, [' one', '-two', '+three']);
      expect(parsed.hunks[1].lines, ['-x', '+y', '+z']);
    });

    test('flags binary files', () {
      expect(parseUnifiedDiff('Binary files /dev/null and b/logo.png differ\n').binary, isTrue);
    });
  });

  test('splitRows pairs removed and added lines and keeps both line numbers for context', () {
    final rows = splitRows(
      Hunk(oldStart: 10, oldLines: 5, newStart: 20, newLines: 5, lines: [' a', '-b', '-c', '+B', ' d', '+e', ' f']),
      0,
    );
    String side(SplitSide? side) => side == null ? '' : '${side.number}${side.row.sign}${side.row.code}';
    expect(
      [for (final row in rows) (side(row.left), side(row.right))],
      [('10 a', '20 a'), ('11-b', '21+B'), ('12-c', ''), ('13 d', '22 d'), ('', '23+e'), ('14 f', '24 f')],
    );
    // 沒變的行兩邊是同一行（評論照它掛）。
    expect(rows[0].left?.row.key, rows[0].right?.row.key);
  });
}
