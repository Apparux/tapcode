// 輸入卡裡的 @ 引用檔案（參考 Claude Code 與 Codex 輸入框的 @）：打 @ 再打幾個字，輸入卡上方列出專案裡對得上的檔案，
// 選了換成「@路徑 」。手機上打長路徑很累，點擊即可。Claude Code 會照 @路徑 把檔案帶進對話；Codex 也認得這個寫法。
// 對應 web/src/mention.ts。
import 'files.dart';

/// 游標前面正在打的 @ 引用：`@` 的位置與後面打的字。
typedef Mention = ({int start, String query});

/// @（或全角 ＠）前面要是開頭或空白（信箱那種不算），後面還沒有空白；允許 iOS 拼音組字分隔符 U+2006 夾在查詢詞中。
final _typing = RegExp(r'(?:^|\s)[@＠]((?:[^\s@＠]|\u2006)*)$');

/// 游標前面正在打的 @ 引用；沒有時是 null。
Mention? mentionAt(String draft, int caret) {
  final before = draft.substring(0, caret.clamp(0, draft.length));
  final match = _typing.firstMatch(before);
  if (match == null) return null;
  final raw = match.group(1)!;
  return (start: before.length - raw.length - 1, query: raw.replaceAll('\u2006', ''));
}

int _depth(String path) => path.split('/').length;

/// 要列出的檔案：還沒打字時先列這段時間改過的（未提交的改動），不夠的用最上層的檔案補滿；打了字照檔名搜尋（跟「文件」
/// 分頁的搜尋一樣：檔名裡相連命中優先）。
List<String> mentionMatches(List<String> files, List<String> changed, String query, [int limit = 8]) {
  if (query.isNotEmpty) return [for (final match in searchFiles(files, query, limit)) match.path];
  final first = changed.take(limit).toList();
  final listed = first.toSet();
  final rest =
      [
        for (final path in files)
          if (!listed.contains(path)) path,
      ]..sort((a, b) {
        final depth = _depth(a) - _depth(b);
        return depth != 0 ? depth : a.compareTo(b);
      });
  return [...first, ...rest].take(limit).toList();
}

final _leadingSpace = RegExp(r'^\s');

/// 選了一個檔案：把「@打的字」換成「@路徑」，後面接一個空白（原本就有就不多加），游標放在空白後面。
({String text, int caret}) insertMention(String draft, Mention mention, String path) {
  var end = mention.start + 1;
  var matched = 0;
  while (end < draft.length && matched < mention.query.length) {
    if (draft.codeUnitAt(end) != 0x2006) matched++;
    end++;
  }
  while (end < draft.length && draft.codeUnitAt(end) == 0x2006) {
    end++;
  }
  final rest = draft.substring(end);
  final ref = '@$path';
  final spaced = _leadingSpace.hasMatch(rest);
  final text = '${draft.substring(0, mention.start)}$ref${spaced ? '' : ' '}$rest';
  return (text: text, caret: mention.start + ref.length + 1);
}
