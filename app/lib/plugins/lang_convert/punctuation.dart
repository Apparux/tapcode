// 轉成臺灣的標點：中文裡的彎引號換成「」『』、間隔號換成「‧」、破折號換成「──」、緊接在中文後面的半形標點換成全形。
// 英文、程式碼、路徑與數字裡的標點不動。搬自 plugins/default/lang-convert/src/zhtw/taiwan-punctuation.ts（語言轉換插件的
// Dart 版，見 engine.dart 開頭）。

final _han = RegExp(r'\p{Script=Han}', unicode: true);

/// 中文的標點、括號與引號：引號旁邊是這些，也算用在中文裡。
final _cjkPunct = RegExp('[　-〿！-･‥…‧─]', unicode: true);

/// 句末或後面能接全形標點的中文符號。
const _cjkClosing = {'」', '』', '）', '》', '〉', '】', '…'};

const _fullWidth = {',': '，', '.': '。', '?': '？', '!': '！', ':': '：', ';': '；'};

bool _isHan(String? ch) => ch != null && _han.hasMatch(ch);
bool _isCjk(String? ch) => ch != null && (_han.hasMatch(ch) || _cjkPunct.hasMatch(ch));
bool _isSpace(String? ch) => ch == ' ' || ch == '\t';
bool _isLineEnd(String? ch) => ch == null || ch == '\n' || ch == '\r';

String? _at(List<String> chars, int index) => index >= 0 && index < chars.length ? chars[index] : null;

/// 從 open 之後找到對應的 close；這一對引號用在中文裡就換。
bool _quotedChinese(List<String> chars, int open, String close, String? before) {
  if (_isCjk(before) || _isCjk(_at(chars, open + 1))) return true;
  final end = chars.indexOf(close, open + 1);
  final inner = end == -1 ? chars.sublist(open + 1) : chars.sublist(open + 1, end);
  return inner.any(_isHan) || (end != -1 && _isCjk(_at(chars, end + 1)));
}

/// 一個字一個字（code point）切開，跟 JS 的 Array.from 一樣。
List<String> codePoints(String text) => [for (final rune in text.runes) String.fromCharCode(rune)];

String taiwanPunctuation(String text) {
  final chars = codePoints(text);
  final out = <String>[];
  var openDouble = 0;
  var openSingle = 0;
  for (var i = 0; i < chars.length; i++) {
    final c = chars[i];
    final prev = out.isEmpty ? null : out.last;
    final next = _at(chars, i + 1);
    if (c == '“') {
      if (_quotedChinese(chars, i, '”', prev)) {
        out.add('「');
        openDouble++;
        continue;
      }
    } else if (c == '”') {
      if (openDouble > 0 || _isCjk(prev) || _isCjk(next)) {
        out.add('」');
        if (openDouble > 0) openDouble--;
        continue;
      }
    } else if (c == '‘') {
      if (_quotedChinese(chars, i, '’', prev)) {
        out.add('『');
        openSingle++;
        continue;
      }
    } else if (c == '’') {
      if (openSingle > 0 || _isCjk(prev)) {
        out.add('』');
        if (openSingle > 0) openSingle--;
        continue;
      }
    } else if ((c == '·' || c == '・') && _isHan(prev) && _isHan(next)) {
      out.add('‧');
      continue;
    } else if (c == '—' && next == '—') {
      out.add('──');
      i++;
      continue;
    } else if (_fullWidth.containsKey(c) &&
        (_isHan(prev) || _cjkClosing.contains(prev ?? '')) &&
        (c != '.' || _isLineEnd(next) || _isSpace(next) || _isCjk(next) || next == '”' || next == '’')) {
      out.add(_fullWidth[c]!);
      if (_isSpace(next) && !_isLineEnd(_at(chars, i + 2)) && !_isSpace(_at(chars, i + 2))) i++;
      continue;
    }
    out.add(c);
  }
  return out.join();
}
