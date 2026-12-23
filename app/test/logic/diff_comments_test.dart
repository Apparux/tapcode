// 搬自 web/src/diffComments.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/diff.dart';
import 'package:tap_code/logic/diff_comments.dart';
import 'package:tap_code/logic/transcript.dart' show Hunk;

DiffComment comment({
  String id = 'c1',
  String path = 'src/app.ts',
  int line = 2,
  bool removed = false,
  String code = 'const user = load();',
  String note = '这里要先判断空值',
  String? by,
}) => DiffComment(id: id, path: path, line: line, removed: removed, code: code, note: note, at: 1, by: by);

CommentDraft draft({String? id, int line = 2, bool removed = false, required String note}) =>
    (id: id, path: 'src/app.ts', line: line, removed: removed, code: 'x();', note: note, by: null);

void main() {
  group('putComment', () {
    test('adds, replaces the comment on the same line, and deletes when emptied', () {
      final one = putComment([], draft(note: ' 先判断空值 '), 10);
      expect(one, hasLength(1));
      expect((one[0].line, one[0].note, one[0].at), (2, '先判断空值', 10));
      // 同一行再寫一次是改那一條，不是多一條；改動前同一個行號是另一行。
      final replaced = putComment(one, draft(note: '改成提前返回'), 11);
      expect(replaced, hasLength(1));
      expect((replaced[0].id, replaced[0].note), (one[0].id, '改成提前返回'));
      expect(putComment(replaced, draft(removed: true, note: '为什么删掉'), 12), hasLength(2));
      // 照 id 改：行號跟著換成現在的（檔案改過、評論找回來的那一行）。
      final moved = putComment(replaced, draft(id: one[0].id, line: 5, note: '还是要判断'), 13);
      expect([for (final item in moved) (item.id, item.line, item.note)], [(one[0].id, 5, '还是要判断')]);
      expect(putComment(moved, draft(id: one[0].id, note: '   ')), isEmpty);
    });
  });

  group('anchorComments', () {
    final rows = hunkRows(
      Hunk(
        oldStart: 1,
        oldLines: 3,
        newStart: 1,
        newLines: 4,
        lines: [' import { load } from "./load";', '-const user = load()', '+', '+const user = load();', ' }'],
      ),
      0,
    );

    test('numbers removed lines from the old file and the rest from the new one', () {
      expect(
        [for (final row in rows) (row.key, row.sign, row.number)],
        [('0:0', ' ', 1), ('0:1', '-', 2), ('0:2', '+', 2), ('0:3', '+', 3), ('0:4', ' ', 4)],
      );
    });

    test('finds the line by side, number and content, then by content nearby', () {
      final removed = comment(id: 'old', line: 2, removed: true, code: 'const user = load()');
      // 檔案又改了：原本在第 2 行，現在內容一樣的在第 3 行。
      final shifted = comment(id: 'moved', line: 2);
      // 內容太短（「}」）不照內容找；內容已經不在了的也找不到。
      final brace = comment(id: 'brace', line: 9, code: '}');
      final gone = comment(id: 'gone', line: 7, code: 'let stale = true;');
      final (:placed, :loose) = anchorComments(rows, [removed, shifted, brace, gone]);
      expect(placed['0:1']?.map((item) => item.id), ['old']);
      expect(placed['0:3']?.map((item) => item.id), ['moved']);
      expect(loose.map((item) => item.id), ['brace', 'gone']);
    });

    test('places review findings that only know the line number', () {
      // 交叉審查只寫了改動後的行號：照新檔的行號掛，不碰刪掉的那一行。
      final finding = comment(id: 'review', line: 2, code: '', by: 'Codex 审查');
      final missing = comment(id: 'far', line: 40, code: '');
      final (:placed, :loose) = anchorComments(rows, [finding, missing]);
      expect(placed['0:2']?.map((item) => item.id), ['review']);
      expect(loose.map((item) => item.id), ['far']);
    });
  });

  group('commentsPrompt', () {
    test('lists comments by file and line with the quoted code', () {
      final text = commentsPrompt([
        comment(id: 'b', path: 'src/z.ts', line: 3, code: '  return 1;', note: '为什么是 1？'),
        comment(id: 'a', line: 12, removed: true, code: 'old();', note: '这行不能删\n别的地方还在用'),
        comment(id: 'c', line: 2, code: '   ', note: '这里加个空行'),
      ]);
      expect(
        text,
        [
          '我看了改动，有 3 条意见：',
          '1. src/app.ts:L2',
          '   这里加个空行',
          '2. src/app.ts:L12（改动前）',
          '   > old();',
          '   这行不能删',
          '   别的地方还在用',
          '3. src/z.ts:L3',
          '   > return 1;',
          '   为什么是 1？',
        ].join('\n'),
      );
    });

    test('shortens very long lines of code', () {
      final text = commentsPrompt([comment(code: 'x' * 500)]);
      expect(text, contains('> ${'x' * 200}…'));
    });
  });

  test('讀回存著的評論，讀不懂的略過', () {
    final saved = comment(by: 'Codex 审查').toJson();
    final back = DiffComment.fromJson(saved)!;
    expect((back.id, back.line, back.removed, back.by), ('c1', 2, false, 'Codex 审查'));
    expect(DiffComment.fromJson({...saved, 'line': '2'}), isNull);
    expect(DiffComment.fromJson('x'), isNull);
  });
}
