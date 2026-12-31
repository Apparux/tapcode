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

/// 更新日誌單行行內排版片段：
/// - 支援 `**粗體**`、`` `行內程式碼` ``、`[文字](https://…)` 與感謝語後的 `@帳號`；
/// - 外部內容一律視為不可信：連結僅允許 `https://`（不含帳密與控制字元），其餘協定降為純文字；
/// - Markdown 圖片 `![alt](url)` 一律不載入圖片、不產生連結，僅保留純文字 `alt`；
/// - 原始 HTML 標籤不解析，維持純文字顯示。
typedef ReleaseNoteInlineSpan = ({String text, bool bold, bool code, String? url});

/// 驗證更新日誌中的超連結網址：僅允許具備有效主機且不含帳密的 `https://` 網址。
String? sanitizeReleaseNoteHttpsUrl(String rawUrl) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty || RegExp(r'[\s\x00-\x1F\x7F]').hasMatch(trimmed)) {
    return null;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      !uri.hasScheme ||
      uri.scheme.toLowerCase() != 'https' ||
      uri.host.trim().isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri.toString();
}

/// 解析單行更新說明為行內片段清單。
List<ReleaseNoteInlineSpan> parseReleaseNoteInline(String text, {bool bold = false}) {
  if (text.isEmpty) return const [];
  final out = <ReleaseNoteInlineSpan>[];
  final plainBuf = StringBuffer();

  void flushPlain() {
    if (plainBuf.isEmpty) return;
    final chunk = plainBuf.toString();
    plainBuf.clear();
    for (final part in parseReleaseNoteThanks(chunk)) {
      if (part.text.isEmpty) continue;
      out.add((text: part.text, bold: bold, code: false, url: part.url));
    }
  }

  var i = 0;
  while (i < text.length) {
    final unit = text.codeUnitAt(i);

    // 1. 行內程式碼：`code` 或 ``code``（內部不解析任何連結或格式）。
    if (unit == 0x60 /* ` */ ) {
      var tickEnd = i;
      while (tickEnd < text.length && text.codeUnitAt(tickEnd) == 0x60) {
        tickEnd++;
      }
      final tickLen = tickEnd - i;
      final closeIdx = _findClosingBackticks(text, tickEnd, tickLen);
      if (closeIdx >= 0) {
        var codeText = text.substring(tickEnd, closeIdx);
        if (codeText.length >= 2 && codeText.startsWith(' ') && codeText.endsWith(' ') && codeText.trim().isNotEmpty) {
          codeText = codeText.substring(1, codeText.length - 1);
        }
        if (codeText.isNotEmpty) {
          flushPlain();
          out.add((text: codeText, bold: bold, code: true, url: null));
          i = closeIdx + tickLen;
          continue;
        }
      }
      plainBuf.write(text.substring(i, tickEnd));
      i = tickEnd;
      continue;
    }

    // 2. Markdown 圖片 `![alt](target)`：先於連結匹配，絕不載入圖片亦不轉成連結。
    if (unit == 0x21 /* ! */ && i + 1 < text.length && text.codeUnitAt(i + 1) == 0x5B /* [ */ ) {
      final parsed = _matchBracketLink(text, i + 1);
      if (parsed != null) {
        flushPlain();
        if (parsed.label.trim().isNotEmpty) {
          out.add((text: parsed.label.trim(), bold: bold, code: false, url: null));
        }
        i = parsed.nextIndex;
        continue;
      }
    }

    // 3. Markdown 連結 `[label](target)`：僅 `https://` 可點擊，其餘協定降為純文字。
    if (unit == 0x5B /* [ */ ) {
      final parsed = _matchBracketLink(text, i);
      if (parsed != null) {
        flushPlain();
        final safeUrl = sanitizeReleaseNoteHttpsUrl(parsed.target);
        var label = parsed.label;
        var linkBold = bold;
        if (label.length > 4 && label.startsWith('**') && label.endsWith('**')) {
          label = label.substring(2, label.length - 2);
          linkBold = true;
        }
        final display = label.isNotEmpty ? label : (safeUrl ?? '');
        if (display.isNotEmpty) {
          out.add((text: display, bold: linkBold, code: false, url: safeUrl));
        }
        i = parsed.nextIndex;
        continue;
      }
    }

    // 4. 粗體 `**text**`（內部可再含行內程式碼、連結與感謝帳號）。
    if (!bold && unit == 0x2A /* * */ && i + 1 < text.length && text.codeUnitAt(i + 1) == 0x2A) {
      final closeIdx = text.indexOf('**', i + 2);
      if (closeIdx > i + 2) {
        flushPlain();
        out.addAll(parseReleaseNoteInline(text.substring(i + 2, closeIdx), bold: true));
        i = closeIdx + 2;
        continue;
      }
    }

    plainBuf.writeCharCode(unit);
    i++;
  }

  flushPlain();
  return out;
}

int _findClosingBackticks(String text, int from, int tickLen) {
  var pos = from;
  while (pos < text.length) {
    final idx = text.indexOf('`', pos);
    if (idx < 0) return -1;
    var runEnd = idx;
    while (runEnd < text.length && text.codeUnitAt(runEnd) == 0x60) {
      runEnd++;
    }
    if (runEnd - idx == tickLen) return idx;
    pos = runEnd;
  }
  return -1;
}

({String label, String target, int nextIndex})? _matchBracketLink(String text, int openBracket) {
  var depth = 0;
  var closeBracket = -1;
  for (var i = openBracket; i < text.length; i++) {
    final ch = text.codeUnitAt(i);
    if (ch == 0x5C /* \ */ && i + 1 < text.length) {
      i++;
      continue;
    }
    if (ch == 0x5B /* [ */ ) {
      depth++;
    } else if (ch == 0x5D /* ] */ ) {
      depth--;
      if (depth == 0) {
        closeBracket = i;
        break;
      }
    }
  }
  if (closeBracket < 0 || closeBracket + 1 >= text.length || text.codeUnitAt(closeBracket + 1) != 0x28 /* ( */ ) {
    return null;
  }
  var parenDepth = 0;
  var closeParen = -1;
  for (var j = closeBracket + 1; j < text.length; j++) {
    final ch = text.codeUnitAt(j);
    if (ch == 0x28 /* ( */ ) {
      parenDepth++;
    } else if (ch == 0x29 /* ) */ ) {
      parenDepth--;
      if (parenDepth == 0) {
        closeParen = j;
        break;
      }
    }
  }
  if (closeParen < 0) return null;
  final label = text.substring(openBracket + 1, closeBracket);
  var rawTarget = text.substring(closeBracket + 2, closeParen).trim();
  // 支援 `<https://...>` 或尾端附帶 `"title"` 的標準 Markdown 連結寫法。
  if (rawTarget.length >= 2 && rawTarget.startsWith('<') && rawTarget.endsWith('>')) {
    rawTarget = rawTarget.substring(1, rawTarget.length - 1).trim();
  } else {
    final titleCut = RegExp(r'''\s+(?:"[^"]*"|'[^']*')\s*$''').firstMatch(rawTarget);
    if (titleCut != null) {
      rawTarget = rawTarget.substring(0, titleCut.start).trim();
    }
  }
  return (label: label, target: rawTarget, nextIndex: closeParen + 1);
}
