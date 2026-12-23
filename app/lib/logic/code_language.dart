// 檔名對應的程式語言（web/src/Preview.tsx 的 LANGUAGE_NAMES、languageOf）：檔案預覽交給「代码高亮」上色，它認不得的照
// 純文字；不是程式碼（txt、log、csv…、沒有副檔名）時是 null。

import 'paths.dart' show fileNameOf;

const _languageNames = {
  'dockerfile': 'dockerfile',
  'containerfile': 'dockerfile',
  'makefile': 'makefile',
  'gnumakefile': 'makefile',
  'cmakelists.txt': 'cmake',
  '.bashrc': 'bash',
  '.zshrc': 'bash',
  '.profile': 'bash',
  '.gitignore': 'bash',
};

final _plain = RegExp(r'^(txt|text|log|out|csv|tsv)$');

String? languageOf(String name) {
  final base = fileNameOf(name).toLowerCase();
  final known = _languageNames[base];
  if (known != null) return known;
  if (base == '.env' || base.startsWith('.env.')) return 'bash';
  final dot = base.lastIndexOf('.');
  if (dot <= 0 || dot == base.length - 1) return null;
  final extension = base.substring(dot + 1);
  return _plain.hasMatch(extension) ? null : extension;
}
