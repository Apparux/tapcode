// 更新日誌貢獻者感謝連結解析：
// 僅將「感谢 …」或「thanks to …」（不分大小寫）後面緊接的 `@帳號` 轉成指向 GitHub 主頁的連結，
// 支援以「、」「,」「，」「 and 」「和」分隔的多位貢獻者；其他位置的 `@`（例如指令提示、套件名、信箱）
// 與不符 GitHub 帳號規則的字樣一律維持純文字，亦不採用記錄中自帶的任何網址。

/// 更新日誌的一段文字；[handle] 與 [url] 非 null 時表示可點擊的 GitHub 貢獻者連結。
typedef ReleaseNotePart = ({String text, String? handle, String? url});

/// GitHub 帳號規則：僅含英數與單一連字號，長度 1–39，開頭與結尾不得為連字號。
final _githubHandle = RegExp(r'^[A-Za-z0-9](?:[A-Za-z0-9]|-(?=[A-Za-z0-9])){0,38}$');

/// 感謝語前綴：「感谢」或「thanks to」（不分大小寫）。
final _thanksLead = RegExp(r'(?:感谢|\bthanks\s+to)', caseSensitive: false);

/// 多人名單之間的分隔符：「、」「,」「，」「 and 」「和」（容許牛津逗號「, and 」）。
final _separator = RegExp(r'^(?:\s*[、,，]\s*(?:(?:and\b|和)\s*)?|\s+and\s+|\s*和\s*)', caseSensitive: false);

/// `@` 之後連續的候選權杖（含可能出現的 `_`、`/` 與內部 `.`，用以拒絕 `@types/node`、雙連字號、過長名稱等反例）。
final _tokenAfterAt = RegExp(r'^[A-Za-z0-9_/-]+(?:\.[A-Za-z0-9_/-]+)*');

/// 檢查 [handle]（不含 `@`）是否符合 GitHub 帳號規則。
bool isValidGitHubHandle(String handle) => _githubHandle.hasMatch(handle);

/// 將單行（或任意片段）[text] 拆為純文字與可點擊的貢獻者連結段落。
/// 網址一律固定為 `https://github.com/<帳號>`。
List<ReleaseNotePart> parseReleaseNoteThanks(String text) {
  if (text.isEmpty || !text.contains('@')) {
    return [(text: text, handle: null, url: null)];
  }
  final links = <({int start, int end, String handle})>[];
  var searchFrom = 0;
  while (searchFrom < text.length) {
    final lead = _thanksLead.firstMatch(text.substring(searchFrom));
    if (lead == null) break;
    var cursor = searchFrom + lead.end;
    cursor = _skipSpaces(text, cursor);
    if (cursor >= text.length || text.codeUnitAt(cursor) != 0x40 /* @ */ ) {
      searchFrom = searchFrom + lead.end;
      continue;
    }
    // 連續掃描由分隔符串起的 `@帳號` 名單。
    while (cursor < text.length && text.codeUnitAt(cursor) == 0x40 /* @ */ ) {
      final atStart = cursor;
      final tokenMatch = _tokenAfterAt.firstMatch(text.substring(atStart + 1));
      if (tokenMatch == null) {
        cursor = atStart + 1;
        break;
      }
      final token = tokenMatch.group(0)!;
      final tokenEnd = atStart + 1 + token.length;
      final followedByAt = tokenEnd < text.length && text.codeUnitAt(tokenEnd) == 0x40 /* @ */;
      if (!followedByAt && isValidGitHubHandle(token)) {
        links.add((start: atStart, end: tokenEnd, handle: token));
      }
      cursor = tokenEnd;
      if (cursor >= text.length) break;
      final sep = _separator.firstMatch(text.substring(cursor));
      if (sep == null) break;
      final nextAt = _skipSpaces(text, cursor + sep.end);
      if (nextAt >= text.length || text.codeUnitAt(nextAt) != 0x40 /* @ */ ) break;
      cursor = nextAt;
    }
    searchFrom = cursor;
  }

  if (links.isEmpty) return [(text: text, handle: null, url: null)];
  final parts = <ReleaseNotePart>[];
  var pos = 0;
  for (final link in links) {
    if (link.start > pos) {
      parts.add((text: text.substring(pos, link.start), handle: null, url: null));
    }
    parts.add((
      text: text.substring(link.start, link.end),
      handle: link.handle,
      url: 'https://github.com/${link.handle}',
    ));
    pos = link.end;
  }
  if (pos < text.length) {
    parts.add((text: text.substring(pos), handle: null, url: null));
  }
  return parts;
}

int _skipSpaces(String text, int index) {
  var i = index;
  while (i < text.length) {
    final code = text.codeUnitAt(i);
    if (code != 0x20 && code != 0x09 && code != 0x3000) break;
    i++;
  }
  return i;
}
