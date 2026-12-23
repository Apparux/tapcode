// 程式碼編輯器照檔名選上色的語言：網頁端 FileEditor.tsx 用 @codemirror/language-data 6.5.2 的
// LanguageDescription.matchFilename（先比每一種語言的檔名規則，再比副檔名；規則與副檔名的大小寫照原樣比，檔名規則對整段
// 傳進來的名稱比：右側欄的檔案是專案裡的路徑，設定檔是檔名）。這裡換成「代码高亮」插件（plugins/code_highlight/）認得的
// highlight.js 名稱，跟對話裡的程式碼上色同一套；網頁端認得、插件沒有的語言（LESS、Groovy、CMake…）照純文字。
// 檔名認不出來時，設定檔照它的格式（json、toml、markdown、yaml）。

/// 檔名規則（language-data 裡有 `filename` 的那幾種，照清單的順序）；highlight.js 名稱是 null 的照純文字。
final _filenames = <(RegExp, String?)>[
  (RegExp(r'^(BUCK|BUILD)$'), 'python'),
  (RegExp(r'^extensions\.conf$'), null), // Asterisk
  (RegExp(r'^CMakeLists\.txt$'), null), // CMake
  (RegExp(r'^Dockerfile$'), 'dockerfile'),
  (RegExp(r'^Jenkinsfile$'), null), // Groovy
  (RegExp(r'nginx.*\.conf$'), 'nginx'),
  (RegExp(r'^(Gemfile|Rakefile)$'), 'ruby'),
  (RegExp(r'^PKGBUILD$'), 'bash'),
];

/// 副檔名（language-data 裡第一個列出它的語言）。列成 null 的是網頁端認成插件沒有的語言（`.m` 是 Mathematica）。
const _extensions = <String, String?>{
  'c': 'c', 'h': 'c', 'ino': 'c', //
  'cpp': 'cpp', 'c++': 'cpp', 'cc': 'cpp', 'cxx': 'cpp', 'hpp': 'cpp', 'h++': 'cpp', 'hh': 'cpp', 'hxx': 'cpp',
  'css': 'css', 'gss': 'css',
  'go': 'go',
  'html': 'xml', 'htm': 'xml', 'handlebars': 'xml', 'hbs': 'xml',
  'java': 'java',
  'js': 'javascript', 'mjs': 'javascript', 'cjs': 'javascript', 'jsx': 'javascript',
  'json': 'json', 'map': 'json', 'jsonld': 'json',
  'md': 'markdown', 'markdown': 'markdown', 'mkd': 'markdown',
  'php': 'php', 'php3': 'php', 'php4': 'php', 'php5': 'php', 'php7': 'php', 'phtml': 'php',
  'pls': 'sql', 'sql': 'sql',
  'BUILD': 'python',
  'bzl': 'python',
  'py': 'python',
  'pyw': 'python',
  'pyx': 'python',
  'pxd': 'python',
  'pxi': 'python',
  'rs': 'rust',
  'scss': 'scss',
  'tsx': 'typescript', 'ts': 'typescript', 'mts': 'typescript', 'cts': 'typescript',
  'xml': 'xml', 'xsl': 'xml', 'xsd': 'xml', 'svg': 'xml', 'vue': 'xml',
  'yaml': 'yaml', 'yml': 'yaml',
  'cs': 'csharp',
  'dart': 'dart',
  'diff': 'diff', 'patch': 'diff',
  'hs': 'haskell',
  'kt': 'kotlin', 'kts': 'kotlin',
  'lua': 'lua',
  'm': null, // Mathematica（比 Objective-C 先列）
  'mm': 'objectivec',
  'pl': 'perl', 'pm': 'perl',
  'ps1': 'powershell', 'psd1': 'powershell', 'psm1': 'powershell',
  'properties': 'ini', 'ini': 'ini', 'in': 'ini',
  'proto': 'protobuf',
  'r': 'r', 'R': 'r',
  'rb': 'ruby',
  'scala': 'scala',
  'sh': 'bash', 'ksh': 'bash', 'bash': 'bash',
  'swift': 'swift',
  'text': 'latex', 'ltx': 'latex', 'tex': 'latex',
  'toml': 'ini',
};

/// 設定檔的格式（`AgentFile.format`）對應的語言。
const _formats = {'json': 'json', 'toml': 'ini', 'markdown': 'markdown', 'yaml': 'yaml'};

final _extension = RegExp(r'\.([^.]+)$');

/// [name]（專案裡的路徑或設定檔的檔名）要用哪一種語言上色（highlight.js 的名稱）；照純文字時是 null。
String? editorLanguageOf(String name, {String? format}) {
  for (final (pattern, language) in _filenames) {
    if (pattern.hasMatch(name)) return language;
  }
  final extension = _extension.firstMatch(name)?.group(1);
  if (extension != null && _extensions.containsKey(extension)) return _extensions[extension];
  return _formats[format];
}
