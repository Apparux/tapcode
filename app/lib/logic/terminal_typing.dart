// 直接鍵入（pages/session/terminal_view.dart 的 _TerminalInput）：輸入法的一次改動換成要送進終端的字。
//
// 輸入法那一邊的輸入框裡放著兩個看不見的字（[typingPlaceholder]），後面是尚未清除的已打好的字與組字中的字。終端的游標
// 在行尾，所以只比較「拿掉組字範圍之後」的字在改動前後差在哪裡：刪掉的字一個送一個 DEL（看不見的字被刪掉，代表在空的
// 輸入框按退格，也送 DEL），換上的字照原樣送出。改動之後還留著的字（差異後面相同的部分）也先刪再重打，終端那一行才跟
// 輸入框一致。
// - 打字、預測列選詞：只多出字，照原樣送出。
// - 從鍵盤的「粘贴」貼上（一次換上好幾個字，又含換行）：跟終端選單的「粘贴」、⌘V 一樣照 logic/keys.dart 的 pasteData
//   送，CLI 開啟括號粘貼時包起來，殼層不會貼上就一行一行執行。單獨的換行（按回車）照舊送回車。
// - 拼音組字（尚未選字）：組字範圍裡的字不算；選字時組字範圍換成選定的字，只送那幾個字。
// - 自動修正、預測列替換前一個詞：刪掉的字送 DEL，再送換上的字（「teh」換成「the」：開頭的「t」相同，送兩個 DEL 再送
//   「he」）。
import 'package:flutter/services.dart' show TextEditingValue;
import 'package:flutter/widgets.dart' show StringCharacters;

import 'keys.dart' show pasteData;

/// 輸入框裡一直放著的兩個看不見的字（零寬空白）：空的輸入框按退格時系統不會通知 App，刪掉它們才知道使用者按退格。
const typingPlaceholder = '\u200b\u200b';

const _zeroWidth = '\u200b';

/// 拼音組字時音節之間的分隔（U+2006，見 ui/ime_commit.dart）：組字沒換字就確定時會帶進來，不送進終端。
const _separator = '\u2006';

/// 輸入法的一次改動要送進終端的：先送 [deletes] 個 DEL，再送 [text]。
typedef TypedEdit = ({int deletes, String text});

/// 輸入法從 [before] 改成 [after]：要送幾個 DEL，接著送哪些字（換行照終端的習慣換成回車）。換上的字超過一個字、又含
/// 換行（從鍵盤貼上多行的字）時照 pasteData 送：[bracketed]（CLI 開啟括號粘貼）時前後包上粘貼標記。
TypedEdit typedEdit(TextEditingValue before, TextEditingValue after, {bool bracketed = false}) {
  final old = _committed(before);
  final now = _committed(after);
  final most = old.length < now.length ? old.length : now.length;
  var head = 0;
  while (head < most && old.codeUnitAt(head) == now.codeUnitAt(head)) {
    head++;
  }
  var tail = 0;
  while (tail < most - head && old.codeUnitAt(old.length - 1 - tail) == now.codeUnitAt(now.length - 1 - tail)) {
    tail++;
  }
  // 不從代理對的中間切開（表情這類一個字兩個碼元的）。
  if (head > 0 && _high(old.codeUnitAt(head - 1))) head--;
  if (tail > 0 && _low(old.codeUnitAt(old.length - tail))) tail--;
  final removed = old.substring(head, old.length - tail);
  final kept = _visible(old.substring(old.length - tail));
  final added = _visible(now.substring(head, now.length - tail));
  final text = added + kept;
  return (
    deletes: removed.replaceAll(_separator, '').characters.length + kept.characters.length,
    // 後面重打的字（[kept]）跟貼上的字一起包進粘貼標記：都是原樣的字，不是按鍵。
    text: _pasted(added) ? pasteData(text, bracketed: bracketed) : text.replaceAll(RegExp(r'\r?\n'), '\r'),
  );
}

/// 一次換上的字是貼上的：超過一個字，又含換行（`\n` 或 `\r`）。單獨的換行是按回車（`\r\n` 也只算一個字），不算。
bool _pasted(String added) => added.characters.length > 1 && added.contains(RegExp('[\r\n]'));

/// 組字中的字（拿掉看不見的字），畫在終端的游標處；沒在組字時是 null。
String? composingText(TextEditingValue value) =>
    _composing(value) ? value.composing.textInside(value.text).replaceAll(_zeroWidth, '') : null;

/// 已確定的字：拿掉組字範圍。
String _committed(TextEditingValue value) =>
    _composing(value) ? value.composing.textBefore(value.text) + value.composing.textAfter(value.text) : value.text;

bool _composing(TextEditingValue value) {
  final range = value.composing;
  return range.isValid && !range.isCollapsed && range.isNormalized && range.end <= value.text.length;
}

/// 終端裡有的字：拿掉看不見的字與拼音的分隔。
String _visible(String text) => text.replaceAll(_zeroWidth, '').replaceAll(_separator, '');

bool _high(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

bool _low(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;
