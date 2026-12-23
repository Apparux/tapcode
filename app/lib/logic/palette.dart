// 「搜索会话与操作」（⌘K、手機會話欄頂上的搜尋鈕）怎麼篩：打的字拆成幾個詞，名稱、說明、關鍵字裡每個詞都找得到才列；
// 只在搜尋時出現的項目（各個設定分類、切換會話的快捷鍵）沒打字時不列；打了字最後多一列「在所有对话里搜索」。對應
// web/src/Palette.tsx 的 matches；測試在 test/logic/palette_test.dart。

/// 打的字拆成詞（小寫、照空白分開）。
List<String> paletteWords(String query) => [
  for (final word in query.trim().toLowerCase().split(RegExp(r'\s+')))
    if (word.isNotEmpty) word,
];

/// 一項符不符合：名稱、說明與關鍵字接起來（小寫）找得到每個詞；[searchOnly] 的項目沒打字時不列。
bool paletteMatch(
  List<String> words, {
  required String label,
  String? detail,
  String? keywords,
  bool searchOnly = false,
}) {
  if (searchOnly && words.isEmpty) return false;
  final haystack = '$label ${detail ?? ''} ${keywords ?? ''}'.toLowerCase();
  return words.every(haystack.contains);
}

/// 上下鍵移動選中的那一列：繞回另一頭；沒有項目時停在 0。
int paletteStep(int active, int delta, int count) {
  final size = count < 1 ? 1 : count;
  return ((active + delta) % size + size) % size;
}
