// 「改动」裡逐行的評論（參考 Codex 審閱面板的行內評論）：點行號在那一行寫評論，一條條攢著，寫好了「放进输入卡」整理成
// 一段話（檔案:行號、那一行的內容、你寫的），你看過再送。依會話分開，存在這台裝置（state/prefs.dart 的 diffComments），
// 放進輸入卡後清掉。對應 web/src/diffComments.ts；測試在 test/logic/diff_comments_test.dart（搬自 diffComments.test.ts）。
import 'diff.dart';

class DiffComment {
  const DiffComment({
    required this.id,
    required this.path,
    required this.line,
    required this.removed,
    required this.code,
    required this.note,
    required this.at,
    this.by,
  });

  final String id;
  final String path;

  /// 行號：刪掉的行（removed）是改動前的行號，其他是改動後的。
  final int line;
  final bool removed;

  /// 那一行的內容：送出時引用；檔案又改了、行號對不上時照它找回那一行。
  final String code;
  final String note;
  final int at;

  /// 不是你寫的：交叉審查的意見寫是誰審查的（「Codex 审查」）。
  final String? by;

  Map<String, Object?> toJson() => {
    'id': id,
    'path': path,
    'line': line,
    'removed': removed,
    'code': code,
    'note': note,
    'at': at,
    'by': ?by,
  };

  /// 讀不懂的傳回 null（網頁端的 valid）。
  static DiffComment? fromJson(Object? value) {
    if (value is! Map) return null;
    final id = value['id'], path = value['path'], line = value['line'], removed = value['removed'];
    final code = value['code'], note = value['note'], at = value['at'], by = value['by'];
    if (id is! String || path is! String || line is! int || removed is! bool) return null;
    if (code is! String || note is! String || at is! num || (by != null && by is! String)) return null;
    return DiffComment(
      id: id,
      path: path,
      line: line,
      removed: removed,
      code: code,
      note: note,
      at: at.toInt(),
      by: by as String?,
    );
  }
}

/// 寫評論、改評論時交進來的：改的是哪一條（id）或哪一行。
typedef CommentDraft = ({String? id, String path, int line, bool removed, String code, String note, String? by});

/// 引用那一行時最多留多少字（壓縮過的檔案一行可能很長）。
const _codeChars = 200;

var _serial = 0;

/// 寫進去：改的是已有的那一條（照 id，或同一行已經有評論）就換掉、位置不變，否則接在後面；寫成空的就刪掉。
List<DiffComment> putComment(List<DiffComment> list, CommentDraft draft, [int? at]) {
  final now = at ?? DateTime.now().millisecondsSinceEpoch;
  final index = list.indexWhere(
    (item) => draft.id != null
        ? item.id == draft.id
        : item.path == draft.path && item.line == draft.line && item.removed == draft.removed,
  );
  final note = draft.note.trim();
  if (note.isEmpty) {
    return index < 0
        ? list
        : [
            for (final (position, item) in list.indexed)
              if (position != index) item,
          ];
  }
  final item = DiffComment(
    id: index < 0 ? '${now.toRadixString(36)}-${(_serial++).toRadixString(36)}' : list[index].id,
    path: draft.path,
    line: draft.line,
    removed: draft.removed,
    code: draft.code,
    note: note,
    at: now,
    by: draft.by == null || draft.by!.isEmpty ? null : draft.by,
  );
  if (index < 0) return [...list, item];
  return [
    for (final (position, old) in list.indexed)
      if (position == index) item else old,
  ];
}

/// 一個檔案的評論掛在 diff 的哪一行（鍵是 DiffRow.key）：同一邊（改動前／後）、同一個行號、內容也一樣的那一行；對不上時
/// （檔案又改了，行號移了）找同一邊內容一樣、離原本最近的那一行（太短的內容像「}」不找，免得掛錯）。都找不到的放進
/// loose，畫在 diff 下面。
({Map<String, List<DiffComment>> placed, List<DiffComment> loose}) anchorComments(
  List<DiffRow> rows,
  List<DiffComment> comments,
) {
  final placed = <String, List<DiffComment>>{};
  final loose = <DiffComment>[];
  for (final comment in comments) {
    bool side(DiffRow row) => (row.sign == '-') == comment.removed;
    // 不知道那一行的內容（交叉審查只寫了行號）：照同一邊的行號掛。
    DiffRow? found = rows
        .where((row) => side(row) && row.number == comment.line && (comment.code.isEmpty || row.code == comment.code))
        .firstOrNull;
    if (found == null && comment.code.trim().length > 2) {
      for (final row in rows) {
        if (side(row) &&
            row.code == comment.code &&
            (found == null || (row.number - comment.line).abs() < (found.number - comment.line).abs())) {
          found = row;
        }
      }
    }
    if (found != null) {
      (placed[found.key] ??= []).add(comment);
    } else {
      loose.add(comment);
    }
  }
  return (placed: placed, loose: loose);
}

/// 「檔案:L行號」，刪掉的行註明是改動前的（跟點行號引用的寫法一樣）。
String lineLabel(String path, int line, bool removed) => '$path:L$line${removed ? '（改动前）' : ''}';

/// 照檔案、行號排好（同一行的照原本的順序）。
List<DiffComment> sortComments(List<DiffComment> comments) {
  final indexed = [for (final (index, comment) in comments.indexed) (index, comment)];
  indexed.sort((a, b) {
    final path = a.$2.path.compareTo(b.$2.path);
    if (path != 0) return path;
    final line = a.$2.line - b.$2.line;
    return line != 0 ? line : a.$1 - b.$1;
  });
  return [for (final (_, comment) in indexed) comment];
}

/// 放進輸入卡的那段話：照檔案、行號排好，每一條是「檔案:行號」、那一行的內容與你寫的。
String commentsPrompt(List<DiffComment> comments) {
  final sorted = sortComments(comments);
  final lines = ['我看了改动，有 ${sorted.length} 条意见：'];
  for (final (index, comment) in sorted.indexed) {
    lines.add('${index + 1}. ${lineLabel(comment.path, comment.line, comment.removed)}');
    final code = comment.code.trim();
    if (code.isNotEmpty) lines.add('   > ${code.length > _codeChars ? '${code.substring(0, _codeChars)}…' : code}');
    for (final line in comment.note.split('\n')) {
      lines.add('   $line'.trimRight());
    }
  }
  return lines.join('\n');
}
