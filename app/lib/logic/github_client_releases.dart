// 原生用戶端直連 GitHub Releases 的純 Dart 解析器（對齊 server/src/update.rs 與 server/src/update/releases.rs）：
// - 正式版與預覽版固定查詢公開倉 `tapaixx/Tap-Code`；開發版查詢本機設定的私有倉 `owner/repo`。
// - 解析 `app-<ver>` 標籤（`app-aa.bb`、`app-pre-aa.bb.cc`、`app-dev-aa.bb.cc`），排除草稿與 `-local.N`，
//   依 `(major, minor, pre)` 由新到舊排序，挑出各平台最新安裝包與最多 5 個較舊相容候選。
// - 要求對應 `.sha256` 附件與附件 `label` 中的 `(build N)`，記錄可選 `.sig` 簽章檔、`apiUrl` 與 `Tap-Code-<ver>-release.json`。
// - 拆分並聚合 `app-*` Release 的中英文雙語更新日誌（`### Changelog`／`### 更新日志`／舊式 `### 更新记录`）。
import 'compat.dart' show canonicalPublicReleaseRepo, normalizeChannel, publicReleaseRepo;
import 'update.dart' show ClientRelease;

/// 每個平台除最新一版外最多保留的較舊候選數量（供相容回退提示）。
const int maxOlderClientCandidates = 5;

/// 聚合更新日誌時最多納入的 `app-*` 版本數。
const int maxClientReleaseNoteVersions = 30;

/// 原生用戶端在 `Tap-Code-<ver>-` 之後的平台附件檔名。
const List<(String, String)> numberedClientPlatformFiles = [
  ('ios', 'ios-unsigned.ipa'),
  ('macos', 'macos-unsigned.dmg'),
  ('android', 'android-arm64.apk'),
  ('windows', 'windows-x64-unsigned.zip'),
  ('windowsSetup', 'windows-x64-setup.exe'),
];

/// 舊格式固定檔名附件（無新格式 `app-*` 候選時的過渡回退）。
const List<(String, String)> legacyClientPlatformFiles = [
  ('ios', 'Tap-Code-ios-unsigned.ipa'),
  ('macos', 'Tap-Code-macos-unsigned.zip'),
  ('android', 'Tap-Code-android-arm64.apk'),
  ('windows', 'Tap-Code-windows-x64-unsigned.zip'),
];

/// 整理並驗證 GitHub 倉庫格式：接受 `owner/repo` 或 `https://github.com/owner/repo[.git]`。
String normalizeGitHubRepo(String raw) {
  var text = raw.trim();
  for (final prefix in const ['https://github.com/', 'http://github.com/', 'github.com/']) {
    if (text.startsWith(prefix)) {
      text = text.substring(prefix.length);
      break;
    }
  }
  while (text.startsWith('/')) {
    text = text.substring(1);
  }
  while (text.endsWith('/')) {
    text = text.substring(0, text.length - 1);
  }
  if (text.endsWith('.git')) {
    text = text.substring(0, text.length - 4);
  }
  final parts = text.split('/');
  if (parts.length != 2) {
    throw const FormatException('私有仓库格式有误，请填写 owner/repo 或 GitHub 仓库地址');
  }
  final validPart = RegExp(r'^[A-Za-z0-9_.-]+$');
  bool isValid(String part) => part.isNotEmpty && part != '.' && part != '..' && validPart.hasMatch(part);
  final owner = parts[0];
  final repo = parts[1];
  if (!isValid(owner) || !isValid(repo)) {
    throw const FormatException('私有仓库格式有误，请填写 owner/repo 或 GitHub 仓库地址');
  }
  return canonicalPublicReleaseRepo('$owner/$repo');
}

/// 驗證並整理 GitHub 訪問權杖：拒絕換行、空白與控制字元。
String validateGitHubToken(String raw) {
  final trimmed = raw.trim();
  for (final rune in trimmed.runes) {
    if (rune <= 0x20 || rune == 0x7F) {
      throw const FormatException('GitHub 访问令牌不能包含换行或空白字符');
    }
  }
  if (RegExp(r'\s').hasMatch(trimmed)) {
    throw const FormatException('GitHub 访问令牌不能包含换行或空白字符');
  }
  return trimmed;
}

/// 從 GitHub 網址擷取 `owner/repo`；非 GitHub 網址或格式不符時回傳 null。
String? _githubRepoFromUrl(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  final uri = Uri.tryParse(raw.trim());
  if (uri == null) return null;
  if (uri.host != 'github.com' && uri.host != 'api.github.com') return null;
  final segs = uri.pathSegments;
  if (uri.host == 'api.github.com') {
    if (segs.length >= 3 && segs[0] == 'repos') {
      try {
        return normalizeGitHubRepo('${segs[1]}/${segs[2]}');
      } on FormatException {
        return null;
      }
    }
    return null;
  }
  if (segs.length >= 2) {
    try {
      return normalizeGitHubRepo('${segs[0]}/${segs[1]}');
    } on FormatException {
      return null;
    }
  }
  return null;
}

/// 檢查網址是否已為 GitHub 的 `app-*` 用戶端發佈頁標籤網址。
bool _isClientTagUrl(String? raw) {
  if (raw == null || raw.isEmpty) return false;
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.host != 'github.com') return false;
  final segs = uri.pathSegments;
  return segs.length == 5 && segs[2] == 'releases' && segs[3] == 'tag' && segs[4].startsWith('app-');
}

/// 為已發佈版本號組出 `https://github.com/<owner>/<repo>/releases/tag/app-<ver>`；
/// 本機建置（空字串、非新格式或 `-local.N`）與缺少開發倉庫時回傳 null。
String? _clientTagUrlForVersion(
  String? rawVersion, {
  String? channelHint,
  String? preferredRepo,
  String? devRepo,
  String publicRepo = publicReleaseRepo,
}) {
  final ver = rawVersion?.trim() ?? '';
  final parsed = NumberedClientVersion.tryParse(ver);
  if (parsed == null || parsed.isLocal) return null;
  final isDev = parsed.isDev || normalizeChannel(channelHint) == 'dev';
  String? repo;
  if (preferredRepo != null && preferredRepo.trim().isNotEmpty) {
    try {
      repo = normalizeGitHubRepo(preferredRepo);
    } on FormatException {
      repo = null;
    }
  }
  if (repo == null) {
    if (isDev) {
      if (devRepo != null && devRepo.trim().isNotEmpty) {
        try {
          repo = normalizeGitHubRepo(devRepo);
        } on FormatException {
          repo = null;
        }
      }
    } else {
      repo = publicRepo;
    }
  }
  if (repo == null || repo.isEmpty) return null;
  return 'https://github.com/$repo/releases/tag/app-$ver';
}

/// 從單一 [ClientRelease] 取得其用戶端發佈頁網址（絕不落到 `core-*` 或發佈清單）。
String? _clientPageUrlForRelease(
  ClientRelease? item, {
  String? snapRepo,
  String? devRepo,
  String publicRepo = publicReleaseRepo,
}) {
  if (item == null) return null;
  if (_isClientTagUrl(item.page)) return item.page!.trim();
  final repo = _githubRepoFromUrl(item.page) ?? _githubRepoFromUrl(item.url) ?? snapRepo;
  final fromVer = _clientTagUrlForVersion(
    item.version,
    channelHint: item.channel,
    preferredRepo: repo,
    devRepo: devRepo,
    publicRepo: publicRepo,
  );
  if (fromVer != null) return fromVer;
  final page = item.page?.trim();
  if (page != null && page.contains('/releases/tag/') && !page.contains('/releases/tag/core-')) {
    return page;
  }
  return null;
}

/// 計算所有原生用戶端共用的「前往发布页面」網址：
/// - 有新版本時打開該新版本的用戶端發佈頁（`.../releases/tag/app-<ver>`）；
/// - 已是最新時打開目前頻道最新用戶端版本的發佈頁；
/// - 尚未檢查或查詢失敗時，依本機已安裝的版本與該版本的頻道推算（開發版用開發倉庫，正式版與預覽版用公開倉）；
/// - 只有本機版本號也無法推算（例如自己建置的版本或缺少開發倉庫）時才退回發佈清單。
String clientReleasePageUrl({
  ClientRelease? release,
  ClientRelease? candidate,
  String? snapTopVersion,
  String? snapRepo,
  bool snapHasError = false,
  required String ownVersion,
  String? ownChannel,
  String? devRepo,
  String publicRepo = publicReleaseRepo,
  String? fallbackListRepo,
}) {
  final fromRelease = _clientPageUrlForRelease(release, snapRepo: snapRepo, devRepo: devRepo, publicRepo: publicRepo);
  if (fromRelease != null) return fromRelease;

  final fromCandidate = _clientPageUrlForRelease(
    candidate,
    snapRepo: snapRepo,
    devRepo: devRepo,
    publicRepo: publicRepo,
  );
  if (fromCandidate != null) return fromCandidate;

  if (!snapHasError) {
    final fromSnapTop = _clientTagUrlForVersion(
      snapTopVersion,
      preferredRepo: snapRepo,
      devRepo: devRepo,
      publicRepo: publicRepo,
    );
    if (fromSnapTop != null) return fromSnapTop;
  }

  final ownVer = ownVersion.trim();
  final parsedOwn = NumberedClientVersion.tryParse(ownVer);
  if (parsedOwn != null && !parsedOwn.isLocal) {
    final inferredChannel =
        normalizeChannel(ownChannel) ?? (parsedOwn.isDev ? 'dev' : (parsedOwn.isPreview ? 'preview' : 'stable'));
    final fromOwn = _clientTagUrlForVersion(
      ownVer,
      channelHint: inferredChannel,
      devRepo: devRepo,
      publicRepo: publicRepo,
    );
    if (fromOwn != null) return fromOwn;
  }

  var listRepo = publicRepo;
  if (fallbackListRepo != null && fallbackListRepo.trim().isNotEmpty) {
    try {
      listRepo = normalizeGitHubRepo(fallbackListRepo);
    } on FormatException {
      listRepo = publicRepo;
    }
  }
  return 'https://github.com/$listRepo/releases';
}

int? _parseNonLeadingZeroUint(String text) {
  if (text.isEmpty) return null;
  if (text.length > 1 && text.startsWith('0')) return null;
  for (var i = 0; i < text.length; i++) {
    final code = text.codeUnitAt(i);
    if (code < 0x30 || code > 0x39) return null;
  }
  return int.tryParse(text);
}

int? _parsePositiveUint(String text) {
  final value = _parseNonLeadingZeroUint(text);
  return value != null && value > 0 ? value : null;
}

/// 新格式版本號：`aa.bb`、`pre-aa.bb.cc`、`dev-aa.bb.cc`（以及 `-local.N`，發佈清單會略過本機建置）。
class NumberedClientVersion implements Comparable<NumberedClientVersion> {
  const NumberedClientVersion({required this.major, required this.minor, this.pre, this.prefix, this.local});

  final int major;
  final int minor;
  final int? pre;
  final String? prefix;
  final int? local;

  bool get isPreview => pre != null;
  bool get isDev => prefix == 'dev';
  bool get isLocal => local != null;

  static NumberedClientVersion? tryParse(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    String? prefix;
    String? rest;
    if (text.startsWith('pre-')) {
      prefix = 'pre';
      rest = text.substring(4);
    } else if (text.startsWith('dev-')) {
      prefix = 'dev';
      rest = text.substring(4);
    }
    if (prefix != null && rest != null) {
      String main = rest;
      int? local;
      final localIdx = rest.indexOf('-local.');
      if (localIdx >= 0) {
        main = rest.substring(0, localIdx);
        local = _parsePositiveUint(rest.substring(localIdx + '-local.'.length));
        if (local == null) return null;
      }
      final parts = main.split('.');
      if (parts.length != 3) return null;
      final major = _parseNonLeadingZeroUint(parts[0]);
      final minor = _parseNonLeadingZeroUint(parts[1]);
      final pre = _parsePositiveUint(parts[2]);
      if (major == null || minor == null || pre == null) return null;
      return NumberedClientVersion(major: major, minor: minor, pre: pre, prefix: prefix, local: local);
    }

    final parts = text.split('.');
    if (parts.length != 2) return null;
    final major = _parseNonLeadingZeroUint(parts[0]);
    final minor = _parseNonLeadingZeroUint(parts[1]);
    if (major == null || minor == null) return null;
    if (major == 0 && minor == 0) return null;
    return NumberedClientVersion(major: major, minor: minor);
  }

  @override
  int compareTo(NumberedClientVersion other) {
    final majorCmp = major.compareTo(other.major);
    if (majorCmp != 0) return majorCmp;
    final minorCmp = minor.compareTo(other.minor);
    if (minorCmp != 0) return minorCmp;
    // 同一個 aa.bb 的預覽／開發版排在該正式版之後（0.1 < pre-0.1.1 < 0.2）。
    return (pre ?? 0).compareTo(other.pre ?? 0);
  }

  @override
  bool operator ==(Object other) => other is NumberedClientVersion && compareTo(other) == 0;

  @override
  int get hashCode => Object.hash(major, minor, pre ?? 0);

  @override
  String toString() {
    if (pre == null) return '$major.$minor';
    final pfx = prefix ?? 'pre';
    if (local == null) return '$pfx-$major.$minor.$pre';
    return '$pfx-$major.$minor.$pre-local.$local';
  }
}

/// 從 GitHub Release Asset 的 `label` 解析建置號（例如 `Tap-Code-0.1-macos-unsigned.dmg (build 431)` → `431`）。
int? parseAssetBuildNumber(String? label) {
  if (label == null || label.isEmpty) return null;
  final idx = label.lastIndexOf('build');
  if (idx < 0) return null;
  var rest = label.substring(idx + 'build'.length);
  var start = 0;
  while (start < rest.length) {
    final ch = rest[start];
    if (ch == ' ' || ch == ':' || ch == '=') {
      start++;
    } else {
      break;
    }
  }
  rest = rest.substring(start);
  var end = 0;
  while (end < rest.length) {
    final code = rest.codeUnitAt(end);
    if (code >= 0x30 && code <= 0x39) {
      end++;
    } else {
      break;
    }
  }
  if (end == 0) return null;
  final parsed = int.tryParse(rest.substring(0, end));
  return parsed != null && parsed > 0 ? parsed : null;
}

/// GitHub Release 附件描述。
class GitHubReleaseAsset {
  const GitHubReleaseAsset({
    required this.id,
    required this.name,
    required this.size,
    this.label,
    this.browserDownloadUrl,
    this.apiUrl,
  });

  static GitHubReleaseAsset? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name'];
    if (name is! String || name.trim().isEmpty) return null;
    String? nonEmpty(Object? v) {
      if (v is! String) return null;
      final t = v.trim();
      return t.isEmpty ? null : t;
    }

    return GitHubReleaseAsset(
      id: (raw['id'] as num?)?.toInt() ?? 0,
      name: name.trim(),
      size: (raw['size'] as num?)?.toInt() ?? 0,
      label: nonEmpty(raw['label']),
      browserDownloadUrl: nonEmpty(raw['browser_download_url']),
      apiUrl: nonEmpty(raw['url']),
    );
  }

  final int id;
  final String name;
  final int size;
  final String? label;
  final String? browserDownloadUrl;
  final String? apiUrl;
}

/// `Tap-Code-<ver>-release.json` 中的用戶端相容等級後設資料。
class ClientReleaseMeta {
  const ClientReleaseMeta({this.version, this.build, this.clientApiLevel, this.minCoreLevel, this.minCoreVersion});

  static ClientReleaseMeta? fromJson(Object? raw) {
    if (raw is! Map) return null;
    int? positiveInt(Object? v) {
      if (v is num && v.toInt() > 0) return v.toInt();
      if (v is String) {
        final parsed = int.tryParse(v.trim());
        if (parsed != null && parsed > 0) return parsed;
      }
      return null;
    }

    String? nonEmpty(Object? v) {
      if (v is num) return v.toInt().toString();
      if (v is String) {
        final t = v.trim();
        return t.isEmpty ? null : t;
      }
      return null;
    }

    return ClientReleaseMeta(
      version: nonEmpty(raw['version']),
      build: nonEmpty(raw['build']),
      clientApiLevel: positiveInt(raw['clientApiLevel']),
      minCoreLevel: positiveInt(raw['minCoreLevel']),
      minCoreVersion: nonEmpty(raw['minCoreVersion']) ?? nonEmpty(raw['minCore']),
    );
  }

  final String? version;
  final String? build;
  final int? clientApiLevel;
  final int? minCoreLevel;
  final String? minCoreVersion;
}

/// 解析出的單一平台候選安裝包與其版本後設附件。
class ParsedClientCandidate {
  const ParsedClientCandidate({required this.release, this.numberedVersion, this.metaAsset, this.publishedAt});

  final ClientRelease release;
  final NumberedClientVersion? numberedVersion;
  final GitHubReleaseAsset? metaAsset;
  final String? publishedAt;
}

/// 單一頻道從 GitHub Releases 清單解析出的所有平台候選與雙語更新日誌。
class ParsedClientChannelReleases {
  const ParsedClientChannelReleases({
    required this.channel,
    required this.repo,
    this.latestByPlatform = const {},
    this.olderByPlatform = const {},
    this.topVersion,
    this.topPublishedAt,
    this.topPageUrl,
    this.notes = '',
    this.notesZh = '',
    this.notesEn = '',
    this.releaseNotes = '',
    this.releaseNotesZh = '',
    this.releaseNotesEn = '',
  });

  final String channel;
  final String repo;
  final Map<String, ParsedClientCandidate> latestByPlatform;
  final Map<String, List<ParsedClientCandidate>> olderByPlatform;
  final String? topVersion;
  final String? topPublishedAt;
  final String? topPageUrl;
  final String notes;
  final String notesZh;
  final String notesEn;
  final String releaseNotes;
  final String releaseNotesZh;
  final String releaseNotesEn;

  /// 依指定語言（`zh` 或 `en`）取得完整更新日誌。
  String? releaseNotesForLang(String lang) {
    if (lang == 'en') {
      if (releaseNotesEn.trim().isNotEmpty) return releaseNotesEn;
      if (notesEn.trim().isNotEmpty) return notesEn;
    } else {
      if (releaseNotesZh.trim().isNotEmpty) return releaseNotesZh;
      if (notesZh.trim().isNotEmpty) return notesZh;
    }
    return releaseNotes.trim().isNotEmpty ? releaseNotes : (notes.trim().isNotEmpty ? notes : null);
  }
}

class _GhRelease {
  const _GhRelease({
    required this.tagName,
    required this.draft,
    required this.prerelease,
    this.body,
    this.publishedAt,
    this.htmlUrl,
    this.assets = const [],
  });

  static _GhRelease? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final tag = raw['tag_name'];
    if (tag is! String || tag.trim().isEmpty) return null;
    String? nonEmpty(Object? v) {
      if (v is! String) return null;
      final t = v.trim();
      return t.isEmpty ? null : t;
    }

    final rawAssets = raw['assets'];
    return _GhRelease(
      tagName: tag.trim(),
      draft: raw['draft'] == true,
      prerelease: raw['prerelease'] == true,
      body: raw['body'] is String ? raw['body'] as String : null,
      publishedAt: nonEmpty(raw['published_at']),
      htmlUrl: nonEmpty(raw['html_url']),
      assets: [
        if (rawAssets is List)
          for (final item in rawAssets) ?GitHubReleaseAsset.fromJson(item),
      ],
    );
  }

  final String tagName;
  final bool draft;
  final bool prerelease;
  final String? body;
  final String? publishedAt;
  final String? htmlUrl;
  final List<GitHubReleaseAsset> assets;

  GitHubReleaseAsset? assetNamed(String name) {
    for (final asset in assets) {
      if (asset.name == name) return asset;
    }
    return null;
  }
}

class _ListedAppRelease {
  const _ListedAppRelease({required this.version, required this.versionText, required this.release});

  final NumberedClientVersion version;
  final String versionText;
  final _GhRelease release;
}

bool _isLegacyStableSemver(String tag) {
  if (!tag.startsWith('v')) return false;
  final clean = tag.substring(1).split('+').first;
  if (clean.contains('-')) return false;
  final parts = clean.split('.');
  if (parts.length != 3) return false;
  return parts.every((part) => int.tryParse(part) != null);
}

/// 將單一 Release body 拆分為（簡中段落, 英文段落），略過前方的「### 下载哪个」對照表（對齊 releases.rs `split_release_body_langs`）。
({String zh, String en}) splitReleaseBodyLangs(String body) {
  final lines = body.split(RegExp(r'\r?\n'));
  final hasHeadings = lines.any((line) {
    final t = line.trim();
    return t == '### Changelog' ||
        t.startsWith('### Changelog ') ||
        t == '### 更新日志' ||
        t.startsWith('### 更新日志 ') ||
        t.startsWith('### 更新记录');
  });
  if (!hasHeadings) {
    final trimmed = body.trim();
    return (zh: trimmed, en: trimmed);
  }

  var mode = 'skip'; // 'skip' | 'en' | 'zh' | 'interleaved'
  final zh = <String>[];
  final en = <String>[];
  var i = 0;
  while (i < lines.length) {
    final line = lines[i];
    final trimmed = line.trim();
    if (trimmed == '### Changelog' || trimmed.startsWith('### Changelog ')) {
      mode = 'en';
      i++;
      continue;
    }
    if (trimmed == '### 更新日志' || trimmed.startsWith('### 更新日志 ')) {
      mode = 'zh';
      i++;
      continue;
    }
    if (trimmed.startsWith('### 更新记录')) {
      final rest = trimmed.substring('### 更新记录'.length);
      if (rest.isEmpty || rest.startsWith(' ') || rest.startsWith('/')) {
        mode = 'interleaved';
        i++;
        continue;
      }
    }
    if (trimmed.startsWith('### ')) {
      mode = 'skip';
      i++;
      continue;
    }
    switch (mode) {
      case 'en':
        en.add(line);
      case 'zh':
        zh.add(line);
      case 'interleaved':
        if (line.startsWith('- ') && i + 1 < lines.length) {
          final next = lines[i + 1];
          final nextTrim = next.trim();
          if (next.startsWith('  ') && nextTrim.isNotEmpty && !nextTrim.startsWith('-') && !nextTrim.startsWith('#')) {
            zh.add(line);
            en.add('- $nextTrim');
            i += 2;
            continue;
          }
        }
        zh.add(line);
        en.add(line);
    }
    i++;
  }

  final zhText = zh.join('\n').trim();
  final enText = en.join('\n').trim();
  if (zhText.isEmpty && enText.isNotEmpty) return (zh: enText, en: enText);
  if (enText.isEmpty && zhText.isNotEmpty) return (zh: zhText, en: zhText);
  return (zh: zhText, en: enText);
}

String _withReleaseHeading(String block, String versionText, String? publishedAt) {
  final trimmed = block.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed.startsWith('#')) return trimmed;
  final datePart = publishedAt != null && publishedAt.length >= 10 ? ' · ${publishedAt.substring(0, 10)}' : '';
  return '## $versionText$datePart\n$trimmed';
}

String _clientChannelLabel(String sourceChannel, NumberedClientVersion version) {
  if (sourceChannel == 'dev' || version.isDev) return 'dev';
  if (version.isPreview) return 'preview';
  return 'stable';
}

/// 解析 GitHub `/repos/<owner>/<repo>/releases` 回傳的 JSON 陣列。
ParsedClientChannelReleases parseGitHubClientReleases(
  List<dynamic> rawReleases, {
  required String channel,
  String repo = publicReleaseRepo,
  String? installedVersion,
}) {
  final sourceChannel = normalizeChannel(channel) ?? 'stable';
  final includesPreviews = sourceChannel != 'stable';
  final releases = <_GhRelease>[
    for (final item in rawReleases)
      if (_GhRelease.fromJson(item) case final r? when !r.draft) r,
  ];

  final appListed = <_ListedAppRelease>[];
  for (final release in releases) {
    if (!release.tagName.startsWith('app-')) continue;
    final parsed = NumberedClientVersion.tryParse(release.tagName.substring(4));
    if (parsed == null || parsed.isLocal) continue;
    if (!includesPreviews && parsed.isPreview) continue;
    appListed.add(_ListedAppRelease(version: parsed, versionText: parsed.toString(), release: release));
  }
  appListed.sort((a, b) => b.version.compareTo(a.version));

  final latestByPlatform = <String, ParsedClientCandidate>{};
  final olderByPlatform = <String, List<ParsedClientCandidate>>{};

  for (final (platform, suffix) in numberedClientPlatformFiles) {
    final candidates = <ParsedClientCandidate>[];
    for (final item in appListed) {
      final fileName = 'Tap-Code-${item.versionText}-$suffix';
      final asset = item.release.assetNamed(fileName);
      if (asset == null) continue;
      final sha256 = item.release.assetNamed('$fileName.sha256');
      if (sha256 == null) continue;
      final build = parseAssetBuildNumber(asset.label);
      final url = asset.browserDownloadUrl;
      if (build == null || url == null || url.isEmpty) continue;
      final sig = item.release.assetNamed('$fileName.sig');
      final metaAsset = item.release.assetNamed('Tap-Code-${item.versionText}-release.json');
      candidates.add(
        ParsedClientCandidate(
          numberedVersion: item.version,
          metaAsset: metaAsset,
          publishedAt: item.release.publishedAt,
          release: ClientRelease(
            platform: platform,
            build: build,
            name: asset.name,
            size: asset.size,
            url: url,
            sha256Url: sha256.browserDownloadUrl,
            sigUrl: sig?.browserDownloadUrl,
            apiUrl: asset.apiUrl,
            sha256ApiUrl: sha256.apiUrl,
            sigApiUrl: sig?.apiUrl,
            page: item.release.htmlUrl,
            version: item.versionText,
            channel: _clientChannelLabel(sourceChannel, item.version),
          ),
        ),
      );
    }
    if (candidates.isNotEmpty) {
      latestByPlatform[platform] = candidates.first;
      if (candidates.length > 1) {
        olderByPlatform[platform] = List.unmodifiable(candidates.skip(1).take(maxOlderClientCandidates));
      }
    }
  }

  // 舊格式固定檔名過渡回退（僅當該平台尚無任何新格式 `app-*` 候選時）。
  final legacyReleases = <_GhRelease>[
    for (final release in releases)
      if (release.tagName == 'preview' && includesPreviews)
        release
      else if (!release.prerelease && _isLegacyStableSemver(release.tagName))
        release,
  ];
  for (final (platform, legacyName) in legacyClientPlatformFiles) {
    if (latestByPlatform.containsKey(platform)) continue;
    ParsedClientCandidate? best;
    for (final release in legacyReleases) {
      final asset = release.assetNamed(legacyName);
      if (asset == null) continue;
      final build = parseAssetBuildNumber(asset.label);
      final url = asset.browserDownloadUrl;
      if (build == null || url == null || url.isEmpty) continue;
      if (best != null && best.release.build >= build) continue;
      final sha256 = release.assetNamed('$legacyName.sha256');
      final sig = release.assetNamed('$legacyName.sig');
      best = ParsedClientCandidate(
        publishedAt: release.publishedAt,
        release: ClientRelease(
          platform: platform,
          build: build,
          name: asset.name,
          size: asset.size,
          url: url,
          sha256Url: sha256?.browserDownloadUrl,
          sigUrl: sig?.browserDownloadUrl,
          apiUrl: asset.apiUrl,
          sha256ApiUrl: sha256?.apiUrl,
          sigApiUrl: sig?.apiUrl,
          page: release.htmlUrl,
          channel: release.tagName == 'preview' ? 'preview' : 'stable',
        ),
      );
    }
    if (best != null) {
      latestByPlatform[platform] = best;
    }
  }

  // 聚合最近 30 個 `app-*` 版本的雙語更新日誌。
  final zhBlocks = <String>[];
  final enBlocks = <String>[];
  final newerZhBlocks = <String>[];
  final newerEnBlocks = <String>[];
  final floor = installedVersion != null ? NumberedClientVersion.tryParse(installedVersion) : null;

  for (final item in appListed.take(maxClientReleaseNoteVersions)) {
    final body = item.release.body;
    if (body == null || body.trim().isEmpty) continue;
    final (:zh, :en) = splitReleaseBodyLangs(body);
    final formattedZh = _withReleaseHeading(zh, item.versionText, item.release.publishedAt);
    final formattedEn = _withReleaseHeading(en, item.versionText, item.release.publishedAt);
    if (formattedZh.isNotEmpty) zhBlocks.add(formattedZh);
    if (formattedEn.isNotEmpty) enBlocks.add(formattedEn);
    final isNewer = floor == null || item.version.compareTo(floor) > 0;
    if (isNewer) {
      if (formattedZh.isNotEmpty) newerZhBlocks.add(formattedZh);
      if (formattedEn.isNotEmpty) newerEnBlocks.add(formattedEn);
    }
  }

  final releaseNotesZh = zhBlocks.join('\n\n');
  final releaseNotesEn = enBlocks.join('\n\n');
  final notesZh = newerZhBlocks.isNotEmpty ? newerZhBlocks.join('\n\n') : releaseNotesZh;
  final notesEn = newerEnBlocks.isNotEmpty ? newerEnBlocks.join('\n\n') : releaseNotesEn;
  final validVersions = {
    for (final candidate in latestByPlatform.values)
      if (candidate.release.version != null) candidate.release.version!,
  };
  final top = appListed.where((item) => validVersions.contains(item.versionText)).firstOrNull ?? appListed.firstOrNull;

  return ParsedClientChannelReleases(
    channel: sourceChannel,
    repo: repo,
    latestByPlatform: Map.unmodifiable(latestByPlatform),
    olderByPlatform: Map.unmodifiable(olderByPlatform),
    topVersion: top?.versionText,
    topPublishedAt: top?.release.publishedAt,
    topPageUrl: top?.release.htmlUrl ?? 'https://github.com/$repo/releases',
    notes: notesZh,
    notesZh: notesZh,
    notesEn: notesEn,
    releaseNotes: releaseNotesZh,
    releaseNotesZh: releaseNotesZh,
    releaseNotesEn: releaseNotesEn,
  );
}
