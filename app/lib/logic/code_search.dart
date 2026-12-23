// 程式碼編輯器的搜尋與取代（ui/code_search_panel.dart），照網頁端 CodeMirror 的 @codemirror/search（SearchQuery）：
// - 不分大小寫，勾「match case」才分；勾「regexp」時是正規表示式；勾「by word」時前後要是字的邊界。
// - 不是正規表示式時，搜尋與取代的字裡 `\n`、`\r`、`\t`、`\\` 換成換行、Tab、反斜線（literal 為 false 時的 unquote）。
// - 正規表示式的取代：`$&` 是整段、`$1`… 是第幾組、`$$` 是一個 `$`。
// - 下一個從選取的結尾往後找，找到最後繞回開頭；上一個從選取的開頭往前找，繞回結尾。只有現在選的這一個時不動。
import 'package:flutter/services.dart' show TextRange;

final _wordChar = RegExp(r'[\p{L}\p{N}_]', unicode: true);

bool _isWord(String text, int at) => at >= 0 && at < text.length && _wordChar.hasMatch(text[at]);

/// 搜尋的條件（CodeMirror 的 SearchQuery）。
class CodeQuery {
  const CodeQuery({
    this.search = '',
    this.replace = '',
    this.caseSensitive = false,
    this.regexp = false,
    this.wholeWord = false,
  });

  final String search;
  final String replace;
  final bool caseSensitive;
  final bool regexp;
  final bool wholeWord;

  CodeQuery copyWith({String? search, String? replace, bool? caseSensitive, bool? regexp, bool? wholeWord}) =>
      CodeQuery(
        search: search ?? this.search,
        replace: replace ?? this.replace,
        caseSensitive: caseSensitive ?? this.caseSensitive,
        regexp: regexp ?? this.regexp,
        wholeWord: wholeWord ?? this.wholeWord,
      );

  static String _unquote(String text) => text.replaceAllMapped(
    RegExp(r'\\([nrt\\])'),
    (match) => switch (match.group(1)) {
      'n' => '\n',
      'r' => '\r',
      't' => '\t',
      _ => r'\',
    },
  );

  RegExp? get _pattern {
    if (search.isEmpty) return null;
    try {
      return RegExp(
        regexp ? search : RegExp.escape(_unquote(search)),
        caseSensitive: caseSensitive,
        multiLine: true,
        unicode: true,
      );
    } on FormatException {
      return null;
    }
  }

  /// 有東西可找、正規表示式寫得對。
  bool get valid => _pattern != null;

  bool _bounded(String text, int start, int end) {
    if (!wholeWord) return true;
    final before = !_isWord(text, start - 1) || !_isWord(text, start);
    final after = !_isWord(text, end) || !_isWord(text, end - 1);
    return before && after;
  }

  /// [from]–[to] 之間的每一個（空的配對略過），最多 [limit] 個。
  List<TextRange> matches(String text, {int from = 0, int? to, int limit = 1000}) {
    final pattern = _pattern;
    if (pattern == null) return const [];
    final end = to ?? text.length;
    final found = <TextRange>[];
    for (final match in pattern.allMatches(text, from)) {
      if (match.start >= end) break;
      if (match.end > end || match.end == match.start) continue;
      if (!_bounded(text, match.start, match.end)) continue;
      found.add(TextRange(start: match.start, end: match.end));
      if (found.length >= limit) break;
    }
    return found;
  }

  /// 下一個（findNext）：從 [selection] 的結尾往後找，沒有時從頭找；找到的只有 [selection] 自己時是 null。
  TextRange? next(String text, TextRange selection) {
    final after = matches(text, from: selection.end, limit: 1);
    final found = after.isNotEmpty ? after.first : matches(text, limit: 1).firstOrNull;
    if (found == null || (found.start == selection.start && found.end == selection.end)) return null;
    return found;
  }

  /// 上一個（findPrevious）：在 [selection] 開頭之前的最後一個，沒有時是整份的最後一個。
  TextRange? previous(String text, TextRange selection) {
    final all = matches(text, limit: 1 << 20);
    if (all.isEmpty) return null;
    final before = all.where((match) => match.end <= selection.start);
    final found = before.isNotEmpty ? before.last : all.last;
    if (found.start == selection.start && found.end == selection.end) return null;
    return found;
  }

  /// [match] 要換成什麼（正規表示式時展開 `$&`、`$1`、`$$`）。
  String replacementFor(String text, TextRange match) {
    final value = _unquote(replace);
    if (!regexp) return value;
    final pattern = _pattern;
    final found = pattern?.matchAsPrefix(text, match.start);
    if (found == null) return value;
    return value.replaceAllMapped(RegExp(r'\$([$&]|\d+)'), (piece) {
      final key = piece.group(1)!;
      if (key == '&') return found.group(0) ?? '';
      if (key == r'$') return r'$';
      final index = int.parse(key);
      if (index > found.groupCount) return piece.group(0)!;
      return found.group(index) ?? '';
    });
  }
}
