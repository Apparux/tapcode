// 檔案預覽 Markdown 的純邏輯：
// 1. 相對與根目錄路徑解析（支援 ./、../、%20、?raw=true、#L10-L20、foo.dart:65、反斜線與磁碟機、file://、<含空格路徑>、/ 先試專案根再試絕對路徑）。
// 2. GitHub 規則的標題錨點（支援中文與重複標題加 -1、-2）。
// 3. 文件常見 HTML 圖片與對齊標記（<img>、<a href>、<picture><source>、<p/div align>）的安全解析，不執行腳本或樣式，拒絕不安全協定。
// 4. 圖片載入失敗原因分類。
import '../api/api.dart' show ApiError;
import '../api/transport.dart' show TransportError;
import 'paths.dart' show fileNameOf, isWindowsPath;

/// 連結目標種類。
enum MarkdownLinkKind {
  /// 同頁標題錨點（`#heading`）。
  anchor,

  /// 專案或磁碟上的本機檔案／資料夾路徑。
  localPath,

  /// 一般外部網址（http/https/mailto/tel）。
  external,

  /// 不安全或無效連結（javascript:、vbscript:、data:、空值）。
  invalid,
}

/// 解析後的 Markdown 連結目標。
class ResolvedMarkdownLink {
  const ResolvedMarkdownLink._({
    required this.kind,
    this.candidates = const [],
    this.displayPath = '',
    this.line,
    this.endLine,
    this.anchor,
    this.url,
    this.trailingSlash = false,
  });

  const ResolvedMarkdownLink.invalid() : this._(kind: MarkdownLinkKind.invalid);

  const ResolvedMarkdownLink.external(String url) : this._(kind: MarkdownLinkKind.external, url: url);

  const ResolvedMarkdownLink.anchor(String anchor) : this._(kind: MarkdownLinkKind.anchor, anchor: anchor);

  const ResolvedMarkdownLink.localPath({
    required List<String> candidates,
    required String displayPath,
    int? line,
    int? endLine,
    String? anchor,
    bool trailingSlash = false,
  }) : this._(
         kind: MarkdownLinkKind.localPath,
         candidates: candidates,
         displayPath: displayPath,
         line: line,
         endLine: endLine,
         anchor: anchor,
         trailingSlash: trailingSlash,
       );

  final MarkdownLinkKind kind;

  /// 依序嘗試的檔案路徑候選（`/` 開頭時先試專案根目錄，再試絕對路徑）。
  final List<String> candidates;

  /// 顯示給使用者的路徑（例如找不到文件時的提示）。
  final String displayPath;
  final int? line;
  final int? endLine;

  /// 頁內或目標 Markdown 檔內的標題錨點（已解碼，未做 slug 化以兼容直接比對與 slug 比對）。
  final String? anchor;
  final String? url;

  /// 原連結是否以 `/` 或 `\` 結尾（提示目標為資料夾）。
  final bool trailingSlash;
}

/// 圖片來源種類。
enum MarkdownImageKind { localPath, remoteUrl, dataUri, invalid }

/// 解析後的 Markdown 圖片目標。
class ResolvedMarkdownImage {
  const ResolvedMarkdownImage._({required this.kind, this.candidates = const [], this.displayName = '', this.url});

  const ResolvedMarkdownImage.invalid([String displayName = ''])
    : this._(kind: MarkdownImageKind.invalid, displayName: displayName);

  const ResolvedMarkdownImage.remoteUrl(String url, String displayName)
    : this._(kind: MarkdownImageKind.remoteUrl, url: url, displayName: displayName);

  const ResolvedMarkdownImage.dataUri(String url)
    : this._(kind: MarkdownImageKind.dataUri, url: url, displayName: '内嵌图片');

  const ResolvedMarkdownImage.localPath({required List<String> candidates, required String displayName})
    : this._(kind: MarkdownImageKind.localPath, candidates: candidates, displayName: displayName);

  final MarkdownImageKind kind;
  final List<String> candidates;
  final String displayName;
  final String? url;
}

final _unsafeScheme = RegExp(r'^(?:javascript|vbscript|data):', caseSensitive: false);
final _externalScheme = RegExp(r'^(?:https?|mailto|tel):', caseSensitive: false);
final _fileScheme = RegExp(r'^file://', caseSensitive: false);
final _dataImageScheme = RegExp(r'^data:image/', caseSensitive: false);
final _httpScheme = RegExp(r'^https?://', caseSensitive: false);
final _hashLineRe = RegExp(r'^L(\d+)(?:-L?(\d+))?$', caseSensitive: false);
final _colonLineRe = RegExp(r':(\d+)(?:-(\d+)|:(\d+))?$');

/// 去掉外層 `<...>` 與前後空白。
String _unwrapTarget(String raw) {
  final trimmed = raw.trim();
  if (trimmed.length >= 2 && trimmed.startsWith('<') && trimmed.endsWith('>')) {
    return trimmed.substring(1, trimmed.length - 1).trim();
  }
  return trimmed;
}

String _safeDecode(String value) {
  try {
    return Uri.decodeComponent(value);
  } on ArgumentError {
    return value;
  } on FormatException {
    return value;
  }
}

/// 取得檔案所在的目錄（以 `/` 正規化，不含尾斜線；位於專案根或無基準檔時回空字串）。
String directoryOfBaseFile(String? baseFilePath) {
  if (baseFilePath == null) return '';
  final norm = baseFilePath.trim().replaceAll(r'\', '/');
  if (norm.isEmpty) return '';
  final slash = norm.lastIndexOf('/');
  if (slash < 0) return '';
  if (slash == 0) return '/';
  // Windows 磁碟根目錄 `C:/README.md` → `C:`。
  return norm.substring(0, slash);
}

/// 正規化 POSIX / Windows 相對或絕對路徑的 `.` 與 `..` 區段。
String _normalizePath(String rawPath) {
  final unified = rawPath.replaceAll(r'\', '/');
  if (unified.isEmpty) return '';

  String prefix = '';
  String body = unified;
  if (unified.startsWith('~/')) {
    prefix = '~/';
    body = unified.substring(2);
  } else if (unified == '~') {
    return '~';
  } else if (isWindowsPath(unified)) {
    // 例：C:/a/b → prefix = 'C:/', body = 'a/b'
    prefix = '${unified.substring(0, 2)}/';
    body = unified.length > 3 ? unified.substring(3) : '';
  } else if (unified.startsWith('/')) {
    prefix = '/';
    body = unified.substring(1);
  }

  final parts = <String>[];
  for (final seg in body.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (parts.isNotEmpty && parts.last != '..') {
        parts.removeLast();
      } else if (prefix.isEmpty) {
        parts.add('..');
      }
      continue;
    }
    parts.add(seg);
  }
  if (prefix.isEmpty) return parts.join('/');
  if (parts.isEmpty) return prefix == '/' ? '/' : prefix;
  return '$prefix${parts.join('/')}';
}

/// 依 [baseFilePath] 展開本機路徑候選清單。
/// - `/` 開頭先當專案根目錄（去掉首斜線），讀不到再當絕對路徑。
/// - `file://` 解析為絕對路徑（處理 Windows `file:///C:/...`）。
/// - 其餘相對路徑依 [baseFilePath] 所在目錄合併；若 [allowProjectRootFallback] 為真（行內程式碼），
///   未以 `./` 或 `../` 開頭且位於子目錄時，亦將原路徑作為第二候選。
List<String> _resolveLocalCandidates(
  String rawPath, {
  required String? baseFilePath,
  required bool fromFileScheme,
  bool allowProjectRootFallback = false,
}) {
  final unified = rawPath.replaceAll(r'\', '/');
  if (unified.isEmpty) return const [];

  if (fromFileScheme) {
    // file:///C:/foo → C:/foo；file:///etc/hosts → /etc/hosts
    var p = unified;
    if (p.length >= 3 && p.startsWith('/') && isWindowsPath(p.substring(1))) {
      p = p.substring(1);
    }
    final norm = _normalizePath(p);
    return norm.isEmpty ? const [] : [norm];
  }

  if (unified.startsWith('~/') || unified == '~' || isWindowsPath(unified)) {
    final norm = _normalizePath(unified);
    return norm.isEmpty ? const [] : [norm];
  }

  if (unified.startsWith('/')) {
    final abs = _normalizePath(unified);
    final rel = _normalizePath(unified.substring(1));
    final out = <String>[];
    if (rel.isNotEmpty && !rel.startsWith('..')) out.add(rel);
    if (abs.isNotEmpty && !out.contains(abs)) out.add(abs);
    return out;
  }

  final baseDir = directoryOfBaseFile(baseFilePath);
  final joined = baseDir.isEmpty
      ? unified
      : baseDir == '/'
      ? '/$unified'
      : '$baseDir/$unified';
  final primary = _normalizePath(joined);
  final out = <String>[if (primary.isNotEmpty) primary];

  if (allowProjectRootFallback && baseDir.isNotEmpty && !unified.startsWith('./') && !unified.startsWith('../')) {
    final fromRoot = _normalizePath(unified);
    if (fromRoot.isNotEmpty && !out.contains(fromRoot)) out.add(fromRoot);
  }
  return out;
}

/// 解析檔案預覽 Markdown 中的連結（`[text](href)`、`<a href>` 或行內程式碼路徑）。
ResolvedMarkdownLink resolveMarkdownLink(
  String rawHref, {
  required String? baseFilePath,
  bool allowProjectRootFallback = false,
}) {
  final unwrapped = _unwrapTarget(rawHref);
  if (unwrapped.isEmpty) return const ResolvedMarkdownLink.invalid();

  if (_unsafeScheme.hasMatch(unwrapped)) return const ResolvedMarkdownLink.invalid();
  if (unwrapped.startsWith('//')) return ResolvedMarkdownLink.external('https:$unwrapped');
  if (_externalScheme.hasMatch(unwrapped)) return ResolvedMarkdownLink.external(unwrapped);

  // 純頁內錨點 `#...`
  if (unwrapped.startsWith('#')) {
    final frag = _safeDecode(unwrapped.substring(1)).trim();
    if (frag.isEmpty) return const ResolvedMarkdownLink.invalid();
    return ResolvedMarkdownLink.anchor(frag);
  }

  var work = unwrapped;
  var fromFileScheme = false;
  if (_fileScheme.hasMatch(work)) {
    fromFileScheme = true;
    work = work.replaceFirst(_fileScheme, '');
    if (work.toLowerCase().startsWith('localhost/')) {
      work = work.substring('localhost'.length);
    }
  } else if (!isWindowsPath(work)) {
    // 攔截其他未知協定（如 `ftp:`、`custom:`），避免把帶 `:行號` 的檔名誤判為協定。
    final withoutLine = work.replaceFirst(_colonLineRe, '');
    if (!isWindowsPath(withoutLine) && RegExp(r'^[a-z][a-z\d+.-]*:', caseSensitive: false).hasMatch(withoutLine)) {
      return const ResolvedMarkdownLink.invalid();
    }
  }

  // 分離 `#fragment`
  String? fragment;
  final hashIdx = work.indexOf('#');
  if (hashIdx >= 0) {
    fragment = work.substring(hashIdx + 1);
    work = work.substring(0, hashIdx);
  }

  // 去掉 `?query`（例如 `?raw=true`）
  final queryIdx = work.indexOf('?');
  if (queryIdx >= 0) {
    work = work.substring(0, queryIdx);
  }

  // 解碼 percent-encoding
  work = _safeDecode(work);

  int? line;
  int? endLine;
  String? anchor;

  if (fragment != null && fragment.isNotEmpty) {
    final decodedFrag = _safeDecode(fragment).trim();
    final lineMatch = _hashLineRe.firstMatch(decodedFrag);
    if (lineMatch != null) {
      final start = int.tryParse(lineMatch.group(1)!);
      final end = lineMatch.group(2) == null ? null : int.tryParse(lineMatch.group(2)!);
      if (start != null && start > 0) {
        line = start;
        endLine = end != null && end >= start ? end : null;
      }
    } else if (decodedFrag.isNotEmpty) {
      anchor = decodedFrag;
    }
  }

  // 尾端 `:line` / `:line-end` / `:line:col`（保留 Windows 磁碟代號 `C:\`）。
  if (line == null) {
    final colonMatch = _colonLineRe.firstMatch(work);
    if (colonMatch != null && colonMatch.start > 1) {
      final start = int.tryParse(colonMatch.group(1)!);
      final end = colonMatch.group(2) == null ? null : int.tryParse(colonMatch.group(2)!);
      if (start != null && start > 0) {
        line = start;
        endLine = end != null && end >= start ? end : null;
        work = work.substring(0, colonMatch.start);
      }
    }
  }

  final trailingSlash = work.endsWith('/') || work.endsWith(r'\');
  final candidates = _resolveLocalCandidates(
    work,
    baseFilePath: baseFilePath,
    fromFileScheme: fromFileScheme,
    allowProjectRootFallback: allowProjectRootFallback,
  );
  if (candidates.isEmpty) {
    if (anchor != null) return ResolvedMarkdownLink.anchor(anchor);
    return const ResolvedMarkdownLink.invalid();
  }
  return ResolvedMarkdownLink.localPath(
    candidates: candidates,
    displayPath: candidates.first,
    line: line,
    endLine: endLine,
    anchor: anchor,
    trailingSlash: trailingSlash,
  );
}

/// 解析檔案預覽 Markdown 中的圖片來源（本機路徑、`http(s)`、`data:image/`）。
ResolvedMarkdownImage resolveMarkdownImage(String rawSrc, {required String? baseFilePath}) {
  final unwrapped = _unwrapTarget(rawSrc);
  if (unwrapped.isEmpty) return const ResolvedMarkdownImage.invalid();

  if (_dataImageScheme.hasMatch(unwrapped)) {
    return ResolvedMarkdownImage.dataUri(unwrapped);
  }
  if (_unsafeScheme.hasMatch(unwrapped)) {
    return ResolvedMarkdownImage.invalid(fileNameOf(unwrapped));
  }
  if (unwrapped.startsWith('//')) {
    final full = 'https:$unwrapped';
    return ResolvedMarkdownImage.remoteUrl(full, _displayNameOfUrl(full));
  }
  if (_httpScheme.hasMatch(unwrapped)) {
    return ResolvedMarkdownImage.remoteUrl(unwrapped, _displayNameOfUrl(unwrapped));
  }

  var work = unwrapped;
  var fromFileScheme = false;
  if (_fileScheme.hasMatch(work)) {
    fromFileScheme = true;
    work = work.replaceFirst(_fileScheme, '');
    if (work.toLowerCase().startsWith('localhost/')) {
      work = work.substring('localhost'.length);
    }
  } else if (!isWindowsPath(work) && RegExp(r'^[a-z][a-z\d+.-]*:', caseSensitive: false).hasMatch(work)) {
    return ResolvedMarkdownImage.invalid(fileNameOf(work));
  }

  // 去掉 `#fragment` 與 `?query`（例如 `?raw=true`）。
  final hashIdx = work.indexOf('#');
  if (hashIdx >= 0) work = work.substring(0, hashIdx);
  final queryIdx = work.indexOf('?');
  if (queryIdx >= 0) work = work.substring(0, queryIdx);
  work = _safeDecode(work);

  final candidates = _resolveLocalCandidates(work, baseFilePath: baseFilePath, fromFileScheme: fromFileScheme);
  if (candidates.isEmpty) return ResolvedMarkdownImage.invalid(fileNameOf(work));
  final name = fileNameOf(candidates.first);
  return ResolvedMarkdownImage.localPath(candidates: candidates, displayName: name.isEmpty ? candidates.first : name);
}

String _displayNameOfUrl(String url) {
  final parsed = Uri.tryParse(url);
  if (parsed == null) return url;
  final seg = parsed.pathSegments.where((s) => s.isNotEmpty).lastOrNull;
  return seg == null ? parsed.host : _safeDecode(seg);
}

// ── GitHub 標題錨點（github-slugger 規則）────────────────────────────────────────────────────────────────────

final _slugStrip = RegExp(r'[^\p{L}\p{N}\s_-]', unicode: true);

/// 照 GitHub 規則把標題純文字轉成錨點 slug：小寫、保留字母（含中文）／數字／空白／連字號／底線、空白改為 `-`。
String githubHeadingSlug(String headingText) {
  final lowered = headingText.trim().toLowerCase();
  final stripped = lowered.replaceAll(_slugStrip, '');
  return stripped.replaceAll(' ', '-');
}

/// 在同一份 Markdown 文件內追蹤標題錨點：重複標題依序加上 `-1`、`-2`（與 GitHub 一致）。
class HeadingSlugger {
  final _seen = <String, int>{};

  String next(String headingText) {
    final base = githubHeadingSlug(headingText);
    if (base.isEmpty) return '';
    final count = _seen[base] ?? 0;
    _seen[base] = count + 1;
    return count == 0 ? base : '$base-$count';
  }
}

/// 比對點擊的錨點（可能是已 slug 化如 `安装步骤-1` 或原文如 `安装步骤`）對應到標題鍵表中的實際鍵。
String? matchHeadingAnchor(String rawAnchor, Iterable<String> slugs) {
  final exact = rawAnchor.trim().toLowerCase();
  if (exact.isEmpty) return null;
  for (final slug in slugs) {
    if (slug == exact) return slug;
  }
  final normalized = githubHeadingSlug(rawAnchor);
  if (normalized.isEmpty) return null;
  for (final slug in slugs) {
    if (slug == normalized) return slug;
  }
  return null;
}

// ── 文件常見 HTML 圖片與對齊標記解析 ────────────────────────────────────────────────────────────────────────

/// 從 `<img ...>` / `<picture>...</picture>` / `<a href><img ...></a>` 擷取出的單張圖片項目。
class PreviewHtmlImageItem {
  const PreviewHtmlImageItem({
    required this.src,
    this.darkSrc,
    this.lightSrc,
    this.alt = '',
    this.widthPx,
    this.widthFraction,
    this.href,
  });

  final String src;
  final String? darkSrc;
  final String? lightSrc;
  final String alt;
  final double? widthPx;
  final double? widthFraction;

  /// 外層 `<a href>`（已濾除不安全協定；無連結或不安全時為 null）。
  final String? href;
}

/// 從 `<p align>` / `<div align>` / 單獨 HTML 圖片區塊解析出的結果。
class PreviewHtmlImageBlock {
  const PreviewHtmlImageBlock({required this.items, this.centered = false});

  final List<PreviewHtmlImageItem> items;
  final bool centered;
}

final _attrRe = RegExp(r'''([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*(?:=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?''');
final _imgTagRe = RegExp(r'<img\b([^>]*?)/?>', caseSensitive: false, dotAll: true);
final _sourceTagRe = RegExp(r'<source\b([^>]*?)/?>', caseSensitive: false, dotAll: true);
final _pictureRe = RegExp(r'<picture\b[^>]*>([\s\S]*?)</picture>', caseSensitive: false);
final _anchorRe = RegExp(r'<a\b([^>]*)>([\s\S]*?)</a>', caseSensitive: false);
final _wrapperBlockRe = RegExp(r'^<(p|div)\b([^>]*)>([\s\S]*?)</\1>\s*$', caseSensitive: false);
final _htmlCommentRe = RegExp(r'<!--[\s\S]*?-->');
final _htmlWhitespaceRe = RegExp(r'[\s\u00a0]+');

Map<String, String> _parseAttrs(String raw) {
  final map = <String, String>{};
  for (final m in _attrRe.allMatches(raw)) {
    final name = m.group(1)!.toLowerCase();
    final value = m.group(2) ?? m.group(3) ?? m.group(4) ?? '';
    map[name] = _decodeHtmlEntities(value);
  }
  return map;
}

String _decodeHtmlEntities(String text) => text
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&apos;', "'");

({double? px, double? fraction}) _parseWidth(String? raw) {
  if (raw == null) return (px: null, fraction: null);
  final s = raw.trim().toLowerCase();
  if (s.isEmpty) return (px: null, fraction: null);
  if (s.endsWith('%')) {
    final pct = double.tryParse(s.substring(0, s.length - 1).trim());
    if (pct != null && pct > 0 && pct <= 100) return (px: null, fraction: pct / 100);
    return (px: null, fraction: null);
  }
  final numStr = s.endsWith('px') ? s.substring(0, s.length - 2).trim() : s;
  final px = double.tryParse(numStr);
  if (px != null && px > 0) return (px: px, fraction: null);
  return (px: null, fraction: null);
}

String? _safeHref(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (_unsafeScheme.hasMatch(trimmed)) return null;
  return trimmed;
}

PreviewHtmlImageItem? _parseImgTag(String attrStr, {String? darkSrc, String? lightSrc, String? href}) {
  final attrs = _parseAttrs(attrStr);
  final src = (attrs['src'] ?? '').trim();
  if (src.isEmpty) return null;
  final width = _parseWidth(attrs['width']);
  return PreviewHtmlImageItem(
    src: src,
    darkSrc: darkSrc,
    lightSrc: lightSrc,
    alt: (attrs['alt'] ?? '').trim(),
    widthPx: width.px,
    widthFraction: width.fraction,
    href: _safeHref(href),
  );
}

PreviewHtmlImageItem? _parsePictureInner(String inner, {String? href}) {
  String? darkSrc;
  String? lightSrc;
  for (final m in _sourceTagRe.allMatches(inner)) {
    final attrs = _parseAttrs(m.group(1) ?? '');
    final media = (attrs['media'] ?? '').toLowerCase();
    final srcset = (attrs['srcset'] ?? '').trim();
    if (srcset.isEmpty) continue;
    // 取 srcset 第一個網址（忽略 `1x`/`2x` 描述符）。
    final firstSrc = srcset.split(',').first.trim().split(RegExp(r'\s+')).first.trim();
    if (firstSrc.isEmpty) continue;
    if (media.contains('prefers-color-scheme') && media.contains('dark')) {
      darkSrc ??= firstSrc;
    } else if (media.contains('prefers-color-scheme') && media.contains('light')) {
      lightSrc ??= firstSrc;
    }
  }
  final img = _imgTagRe.firstMatch(inner);
  if (img == null) return null;
  return _parseImgTag(img.group(1) ?? '', darkSrc: darkSrc, lightSrc: lightSrc, href: href);
}

/// 嘗試把一段 HTML 片段解析為純圖片／連結圖片清單；若夾雜其他非空白文字或非圖片標籤（例如 `<script>`、`<details>`、`<table>`），
/// 回傳 null 讓呼叫端維持原本純文字顯示。
List<PreviewHtmlImageItem>? _parseImageOnlyHtml(String html, {String? outerHref}) {
  final stripped = html.replaceAll(_htmlCommentRe, '').trim();
  if (stripped.isEmpty) return null;

  final items = <PreviewHtmlImageItem>[];
  var cursor = 0;

  while (cursor < stripped.length) {
    // 略過空白與安全換行 `<br>`
    final ws = _htmlWhitespaceRe.matchAsPrefix(stripped, cursor);
    if (ws != null) {
      cursor = ws.end;
      continue;
    }
    final br = RegExp(r'<br\s*/?>', caseSensitive: false).matchAsPrefix(stripped, cursor);
    if (br != null) {
      cursor = br.end;
      continue;
    }

    // `<a href>...</a>`
    final anchor = _anchorRe.matchAsPrefix(stripped, cursor);
    if (anchor != null) {
      final attrs = _parseAttrs(anchor.group(1) ?? '');
      final inner = anchor.group(2) ?? '';
      final sub = _parseImageOnlyHtml(inner, outerHref: attrs['href'] ?? outerHref);
      if (sub == null || sub.isEmpty) return null;
      items.addAll(sub);
      cursor = anchor.end;
      continue;
    }

    // `<picture>...</picture>`
    final picture = _pictureRe.matchAsPrefix(stripped, cursor);
    if (picture != null) {
      final item = _parsePictureInner(picture.group(1) ?? '', href: outerHref);
      if (item == null) return null;
      items.add(item);
      cursor = picture.end;
      continue;
    }

    // `<img ...>`
    final img = _imgTagRe.matchAsPrefix(stripped, cursor);
    if (img != null) {
      final item = _parseImgTag(img.group(1) ?? '', href: outerHref);
      if (item == null) return null;
      items.add(item);
      cursor = img.end;
      continue;
    }

    // 遇到任何其他 HTML 標籤或文字（含 `<script>`、`<style>` 等）：不當作圖片區塊，退回原本純文字。
    return null;
  }

  return items.isEmpty ? null : items;
}

/// 嘗試解析整段 HTML 圖片區塊（`<p align="center">...</p>`、`<div align="center">...</div>`、`<picture>...</picture>`、
/// `<a href><img ...></a>` 或單獨的 `<img ...>`）。不符規則時回傳 null（維持純文字）。
PreviewHtmlImageBlock? parsePreviewHtmlImageBlock(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || !trimmed.startsWith('<')) return null;

  final wrapper = _wrapperBlockRe.firstMatch(trimmed);
  if (wrapper != null) {
    final attrs = _parseAttrs(wrapper.group(2) ?? '');
    final centered = (attrs['align'] ?? '').trim().toLowerCase() == 'center';
    final items = _parseImageOnlyHtml(wrapper.group(3) ?? '');
    if (items == null) return null;
    return PreviewHtmlImageBlock(items: items, centered: centered);
  }

  final items = _parseImageOnlyHtml(trimmed);
  if (items == null) return null;
  return PreviewHtmlImageBlock(items: items, centered: false);
}

/// 在行內嘗試解析單個 `<a href><img ...></a>`、`<picture>...</picture>` 或 `<img ...>`，
/// 回傳消費的字元數與解析出的圖片項目；不符時回傳 null。
({int consumed, PreviewHtmlImageItem item})? parsePreviewInlineHtmlImage(String source, int pos) {
  if (pos >= source.length || source.codeUnitAt(pos) != 0x3C /* < */ ) return null;

  final anchor = _anchorRe.matchAsPrefix(source, pos);
  if (anchor != null) {
    final attrs = _parseAttrs(anchor.group(1) ?? '');
    final items = _parseImageOnlyHtml(anchor.group(2) ?? '', outerHref: attrs['href']);
    if (items != null && items.length == 1) {
      return (consumed: anchor.end - pos, item: items.single);
    }
    return null;
  }

  final picture = _pictureRe.matchAsPrefix(source, pos);
  if (picture != null) {
    final item = _parsePictureInner(picture.group(1) ?? '');
    if (item != null) return (consumed: picture.end - pos, item: item);
    return null;
  }

  final img = _imgTagRe.matchAsPrefix(source, pos);
  if (img != null) {
    final item = _parseImgTag(img.group(1) ?? '');
    if (item != null) return (consumed: img.end - pos, item: item);
    return null;
  }

  return null;
}

// ── 圖片載入失敗原因分類 ────────────────────────────────────────────────────────────────────────────────────

/// 將圖片載入例外分類為簡潔書面語原因：找不到文件、文件太大、格式不支持、网络错误等。
class PreviewImageFailure implements Exception {
  const PreviewImageFailure(this.reason);

  final String reason;

  @override
  String toString() => reason;
}

/// 依後端狀態碼或例外類型回傳給使用者看的原因文字。
String classifyPreviewImageError(Object error) {
  if (error is PreviewImageFailure) return error.reason;
  if (error is ApiError) {
    if (error.status == 404) return '找不到文件';
    if (error.status == 413) return '文件太大';
    if (error.status == 403) return '没有访问权限';
    if (error.status == 400 && error.message.contains('文件夹')) return '这是文件夹';
    if (error.status >= 500) return '网络错误';
  }
  if (error is TransportError) return '网络错误';
  final msg = '$error'.toLowerCase();
  if (msg.contains('not found') || msg.contains('404') || msg.contains('不存在')) return '找不到文件';
  if (msg.contains('413') || msg.contains('too large') || msg.contains('超过 20 mb')) return '文件太大';
  if (msg.contains('format') ||
      msg.contains('decode') ||
      msg.contains('codec') ||
      msg.contains('invalid image') ||
      msg.contains('unsupported') ||
      msg.contains('格式不支持')) {
    return '格式不支持';
  }
  if (msg.contains('socket') ||
      msg.contains('clientexception') ||
      msg.contains('timeout') ||
      msg.contains('connection') ||
      msg.contains('http ')) {
    return '网络错误';
  }
  return '加载失败';
}

/// 判斷後端 `/preview` 錯誤是否代表目標是一個資料夾（server/src/preview.rs: Error::NotFile → 400）。
bool isPreviewDirectoryError(Object error) => error is ApiError && error.status == 400 && error.message.contains('文件夹');

/// 判斷後端 `/preview` 錯誤是否代表找不到檔案（server/src/preview.rs: Error::Missing → 404）。
bool isPreviewNotFoundError(Object error) => error is ApiError && error.status == 404;

/// 展開資料夾時需要一併打開的自身與所有上層資料夾路徑（例：`docs/guides/api` → `['docs', 'docs/guides', 'docs/guides/api']`）。
List<String> ancestorFolderPaths(String folderPath) {
  final norm = _normalizePath(folderPath).replaceAll(RegExp(r'^/+|/+$'), '');
  if (norm.isEmpty) return const [];
  final parts = norm.split('/');
  final out = <String>[];
  var acc = '';
  for (final part in parts) {
    acc = acc.isEmpty ? part : '$acc/$part';
    out.add(acc);
  }
  return out;
}
