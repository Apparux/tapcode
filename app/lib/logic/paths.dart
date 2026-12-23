// 執行機器上的路徑：Linux、macOS 是 `/` 開頭；Windows 是磁碟代號（`D:\code`，也接受 `D:/code`）或網路路徑
// （`\\nas\share`）。路徑是哪一種照字串本身看，不照用戶端自己的系統：手機或 Mac 也可能在管理 Windows 的執行內核。

final _driveStart = RegExp(r'^[A-Za-z]:([\\/]|$)');
final _driveRoot = RegExp(r'^[A-Za-z]:[\\/]*$');
final _windowsSeparators = RegExp(r'[\\/]+');

/// 是 Windows 的路徑（磁碟代號或網路路徑開頭）。
bool isWindowsPath(String path) => _driveStart.hasMatch(path) || path.startsWith(r'\\');

/// 絕對路徑：`/` 開頭，或 Windows 的 `D:\…`、`\\nas\share…`（`D:code` 照目前目錄解析，不算）。
bool isAbsolutePath(String path) =>
    path.startsWith('/') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path) || path.startsWith(r'\\');

/// 是 Windows 的磁碟根目錄（`D:\`、`D:`）。
bool isDriveRoot(String path) => _driveRoot.hasMatch(path.trim());

/// 路徑的分隔符：Windows 的路徑是 `\`，其他是 `/`。
String pathSeparator(String path) => isWindowsPath(path) ? r'\' : '/';

/// 以分隔符結尾（補全時表示要列這一層本身）。
bool endsWithSeparator(String path) => path.endsWith('/') || (isWindowsPath(path) && path.endsWith(r'\'));

/// 磁碟代號（`D:`）；不是 Windows 磁碟路徑時是 null。
String? driveOf(String path) => _driveStart.hasMatch(path) ? path.substring(0, 2).toUpperCase() : null;

/// Windows 路徑拆成各段（網路路徑的主機與分享名稱也各算一段，磁碟代號是第一段）。
List<String> windowsParts(String path) => path.split(_windowsSeparators).where((part) => part.isNotEmpty).toList();

/// 正規化 Windows 路徑：分隔符一律 `\`、去掉結尾的分隔符，磁碟根目錄留成 `D:\`。
String normalizeWindowsPath(String path) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) return '';
  final parts = windowsParts(trimmed);
  if (trimmed.startsWith(r'\\')) return parts.isEmpty ? r'\\' : '\\\\${parts.join(r'\')}';
  if (parts.isEmpty) return trimmed;
  final drive = parts.first.toUpperCase();
  return parts.length == 1 ? '$drive\\' : '$drive\\${parts.skip(1).join(r'\')}';
}

/// 在 [parent] 底下接一段 [name]，分隔符照 [parent]。
String joinPath(String parent, String name) {
  final separator = pathSeparator(parent);
  return endsWithSeparator(parent) ? '$parent$name' : '$parent$separator$name';
}

/// 輸入資料夾路徑的提示：照執行內核的作業系統（`/info` 的 `system.os`）給 Windows 或 Unix 的寫法；未知時用 Unix 的。
String folderPlaceholder(String? os) => os == 'windows' ? r'D:\path\to\folder' : '/path/to/folder';

/// 輸入可執行檔路徑的提示：若目前路徑為 Windows 路徑則顯示 `C:\path\to\<id>.exe`，否則顯示 `/path/to/<id>`。
String executablePlaceholder(String id, {String? current}) =>
    current != null && isWindowsPath(current) ? 'C:\\path\\to\\$id.exe' : '/path/to/$id';

/// 路徑中最後一個 `/` 或 `\` 的索引；皆無時為 `-1`。
int lastSeparatorIndex(String path) {
  final slash = path.lastIndexOf('/');
  final backslash = path.lastIndexOf(r'\');
  return slash > backslash ? slash : backslash;
}

/// 是否包含路徑分隔符（`/` 或 `\`）。
bool hasPathSeparator(String path) => path.contains('/') || path.contains(r'\');

/// 取得路徑最後一段檔名（同時識別 `/` 與 `\`）。
String fileNameOf(String path) {
  final idx = lastSeparatorIndex(path);
  return idx < 0 ? path : path.substring(idx + 1);
}

/// 是否為使用者家目錄相對路徑（`~`、`~/…` 或 `~\…`）。
bool isHomeRelativePath(String path) => path == '~' || path.startsWith('~/') || path.startsWith(r'~\');
