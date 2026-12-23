// 送出的訊息是不是還留在 CLI 的輸入框裡（CLI 沒收到回車）。對應 web/src/unsent.ts 與 protocol.ts 的 withoutObjects
// （逐行搬）；測試在 test/logic/unsent_test.dart（搬自 unsent.test.ts）。會話畫面怎麼用見 state/unsent_watch.dart。
import 'agent_kinds.dart' show cliOf;
import 'steer.dart' show invisibleChars;

/// 比對用：去掉所有空白（CLI 折行時，中文之間會多出換行與縮排）與看不見的字元（Claude Code 收到單行的貼上時刪掉
/// 它們、停在輸入框裡等你再按一次回車，輸入框裡的字就少了這些字元）。
String _bare(String text) => text.replaceAll(invisibleChars, '').replaceAll(RegExp(r'[\s\u0085]+'), '');

/// CLI 把長的貼上內容收成一個標記：Claude Code「[Pasted text #1 +20 lines]」，Codex「[Pasted Content 2270 chars]」。
final _pasted = RegExp(r'\[Pasted (?:text #\d+|Content \d+ chars)', caseSensitive: false);

/// 比對開頭多少字（輸入框可能只畫得下開頭）。
const _headLength = 24;

/// 送出的訊息是不是還在 CLI 的輸入框裡：輸入框裡的文字以這則訊息開頭，或是長的、多行的訊息被收成的貼上標記。讀不到
/// 輸入框（畫面上是選單或別的畫面）時傳回 false：不確定就不提醒。
bool stillInInput(String agent, List<String> screen, String text) {
  final input = cliOf(agent)?.inputText(screen);
  if (input == null || input.isEmpty) return false;
  if (_pasted.hasMatch(input) && (text.length > 200 || text.contains('\n'))) return true;
  final bare = _bare(text);
  final wanted = bare.length > _headLength ? bare.substring(0, _headLength) : bare;
  return wanted.isNotEmpty && _bare(input).startsWith(wanted);
}

/// 從別的 App 複製帶連結或圖片的文字時夾帶的「物件替代字元」（U+FFFC）：純文字裡沒有意義（網頁端 protocol.ts 送進 CLI
/// 前拿掉；曾有一則夾著它的訊息留在 Claude Code 的輸入框裡、沒有送出）。
String withoutObjects(String text) => text.replaceAll('\uFFFC', '');
