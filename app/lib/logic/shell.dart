// shell 命令的語法上色（思考過程裡的命令、工作中那一行、等你確認的命令）：把命令切成幾種片段——命令名、旗標、字串、
// 變數、管線與重導向、關鍵字、前置的環境變數、註解、heredoc 的內文——畫面依種類上色。只是給人看的，不是完整的 shell
// 解析：遇到看不懂的寫法照原樣當成一般的字，不會出錯。切出來的片段接起來一定跟原文一樣（搜尋、複製看的是原文）。
// 對應 web/src/shell.ts，逐行搬過來；測試在 test/logic/shell_test.dart（搬自 web/src/shell.test.ts）。
//
// 跟網頁端的對照：
// - 位置與長度跟網頁端一樣以 UTF-16 的碼元計（Dart 的字串也是），`source[i]` 拿到的是同一個字元。
// - 網頁端讀到結尾之外的 `source[i]` 是 undefined，Dart 會丟例外：可能讀到結尾之外的地方改用 `char(i)`（是 null）。
//   `slice` 的結尾超過長度時網頁端截在結尾，Dart 的 substring 會丟例外：先跟長度取小的。
// - 正規表示式都沒有旗標，Dart 的 RegExp 預設也沒有；`\s` 認得的字元跟 JS 一樣（U+0000–U+FFFF 逐一比過）。網頁端寫在
//   函式裡的正規表示式放到最上面（跟同資料夾其他檔一樣），不在每次切詞時重建。
// - 片段的種類是 enum，名稱照網頁端的字串；只有 `var` 是 Dart 的保留字，寫成 `variable`。片段是 record，比的是內容。
// - 網頁端把字接在最後一段後面（`last.text += text`）。Dart 的字串相加每次都複製整段，逐字相加的長命令（沒有引號的
//   長參數）耗時與長度的平方成正比（20 萬字的參數約 1 秒），所以最後一段先寫進 StringBuffer，種類改變時才收成一段；
//   heredoc 的內文與 bare 也不逐字相加。切出的片段相同。
import 'dart:math';

/// 片段的種類，名稱照網頁端的字串（畫面照它上色，網頁端是 styles.css 的 `.sh-*`）；`var` 是 Dart 的保留字，寫成
/// `variable`。
enum ShellKind { cmd, flag, str, variable, op, kw, env, comment, heredoc }

/// 切出來的一段；[kind] 是 null 的是一般的字，不上色。
typedef ShellToken = ({String text, ShellKind? kind});

/// 關鍵字：後面接的照舊是命令（`in` 例外，後面是一串值）。
const _keywords = {
  'if',
  'then',
  'else',
  'elif',
  'fi',
  'for',
  'while',
  'until',
  'do',
  'done',
  'case',
  'esac',
  'in',
  'function',
  'select',
  '!',
};

/// 這些命令後面接的也是命令（`sudo npm install`、`time cargo build`、`env FOO=1 node`）。
const _prefixes = {'sudo', 'doas', 'nohup', 'exec', 'command', 'builtin', 'time', 'nice', 'env', 'xargs'};

/// 運算子（長的排前面先比對）；後面接的是新的命令的那幾個另外標出來。
const _operators = [
  '&>>',
  '<<<',
  '<<-',
  '&&',
  '||',
  ';;',
  '|&',
  '&>',
  '>>',
  '>&',
  '<&',
  '<<',
  '<>',
  '>|',
  '|',
  '&',
  ';',
  '<',
  '>',
  '(',
  ')',
];
const _startsCommand = {'&&', '||', ';;', '|&', '|', '&', ';', '('};
const _break = {' ', '\t', '\n', '|', '&', ';', '<', '>', '(', ')', '`'};
final _name = RegExp('[A-Za-z0-9_]');

// 網頁端寫在函式裡的正規表示式，照出現的順序排列；用途見使用處。
final _special = RegExp(r'[0-9?@#$!*-]');
final _assignment = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*=');
final _leadingTabs = RegExp(r'^\t+');
final _space = RegExp(r'\s');
final _fd = RegExp(r'^\d+(>>|>&|<&|>|<)(&?\d+|-)?');
final _beforeFd = RegExp(r'[\s;|&(]');
final _heredocTag = RegExp(r'''^[ \t]*(['"]?)([A-Za-z0-9_.-]+)\1''');
final _afterBrace = RegExp(r'\s|;');

List<ShellToken> tokenizeShell(String source) {
  final out = <ShellToken>[];
  // 最後一段的字先寫進這裡，種類改變時才收進 out（見檔案開頭的對照）。
  final tail = StringBuffer();
  ShellKind? tailKind;
  void flush() {
    if (tail.isNotEmpty) out.add((text: tail.toString(), kind: tailKind));
    tail.clear();
  }

  void push(String text, [ShellKind? kind]) {
    if (text.isEmpty) return;
    if (tail.isEmpty || tailKind != kind) {
      flush();
      tailKind = kind;
    }
    tail.write(text);
  }

  final length = source.length;
  // 對應網頁端的 `source[i]`：超出結尾時是 null（網頁端是 undefined）。
  String? char(int i) => i >= 0 && i < length ? source[i] : null;
  var at = 0;
  var command = true;
  var backtick = false;
  // `for x in …`、`case $x in`：關鍵字後面那個字是變數（不是命令），再下一個 `in` 是關鍵字。
  var subject = false;
  var expectIn = false;
  // 這一行的 heredoc（`<<EOF`）：換行之後到結束記號那一行是內文。
  var heredocs = <({String tag, bool strip})>[];

  /// 一段 `$` 開頭的展開（變數、`${…}`），或 `$(`；傳回結束的位置，不是展開時傳回 -1。
  int expansion(int from) {
    final next = char(from + 1);
    if (next == '{') {
      final close = source.indexOf('}', from + 2);
      return close == -1 ? length : close + 1;
    }
    if (next != null && _special.hasMatch(next)) return from + 2;
    var end = from + 1;
    while (end < length && _name.hasMatch(source[end])) {
      end++;
    }
    return end > from + 1 ? end : -1;
  }

  /// 引號裡的字串（單引號沒有跳脫；雙引號、`$'…'` 可以用反斜線跳脫）；傳回結束的位置。
  int quoted(int from, String quote, bool escapes) {
    var end = from + 1;
    while (end < length && source[end] != quote) {
      end += escapes && source[end] == '\\' ? 2 : 1;
    }
    return min(length, end + 1);
  }

  /// 讀一個字（可以由好幾段組成：`--name="a b"`、`"$HOME"/bin`），依它在命令裡的位置上色。
  void word() {
    final start = at;
    // 先看這個字的樣子（只看沒有引號的開頭），決定它是命令、旗標還是一般的值。網頁端逐字接成 bare，這裡找到結尾後
    // 一次取出（原因見檔案開頭的對照）。
    var bareEnd = at;
    while (bareEnd < length && !_break.contains(source[bareEnd]) && !'\'"\$\\'.contains(source[bareEnd])) {
      bareEnd++;
    }
    final bare = source.substring(at, bareEnd);
    ShellKind? role;
    var assignment = 0;
    if (command) {
      final name = _assignment.firstMatch(source.substring(at, min(length, at + 256)));
      if (name != null) {
        assignment = name[0]!.length;
      } else {
        role = _keywords.contains(bare) ? ShellKind.kw : ShellKind.cmd;
      }
    } else if (expectIn && bare == 'in') {
      role = ShellKind.kw;
    } else if (bare.startsWith('-')) {
      role = ShellKind.flag;
    }
    if (assignment != 0) {
      push(source.substring(at, at + assignment), ShellKind.env);
      at += assignment;
    }
    var flagDone = false;
    while (at < length && !_break.contains(source[at])) {
      final ch = source[at];
      if (ch == '\\' && at + 1 < length) {
        push(source.substring(at, at + 2), role == ShellKind.flag ? (flagDone ? null : ShellKind.flag) : role);
        at += 2;
        continue;
      }
      if (ch == "'") {
        final end = quoted(at, "'", false);
        push(source.substring(at, end), ShellKind.str);
        at = end;
        continue;
      }
      if (ch == '"') {
        final end = quoted(at, '"', true);
        // 雙引號裡的變數照樣標成變數（`"$HOME/bin"`）；`$(…)` 留在字串裡。
        var from = at;
        for (var i = at + 1; i < end - 1; i++) {
          if (source[i] == '\\') {
            i++;
            continue;
          }
          if (source[i] != r'$' || source[i + 1] == '(') continue;
          final stop = min(expansion(i), end - 1);
          if (stop <= i) continue;
          push(source.substring(from, i), ShellKind.str);
          push(source.substring(i, stop), ShellKind.variable);
          from = stop;
          i = stop - 1;
        }
        push(source.substring(from, end), ShellKind.str);
        at = end;
        continue;
      }
      if (ch == r'$') {
        if (char(at + 1) == "'") {
          final end = quoted(at + 1, "'", true);
          push(source.substring(at, end), ShellKind.str);
          at = end;
          continue;
        }
        if (char(at + 1) == '(') break;
        final end = expansion(at);
        if (end > 0) {
          push(source.substring(at, end), ShellKind.variable);
          at = end;
          continue;
        }
      }
      // 旗標的值（`--name=value`）不算旗標。
      if (role == ShellKind.flag && !flagDone && ch == '=') {
        push('=', ShellKind.flag);
        flagDone = true;
        at++;
        continue;
      }
      push(ch, role == ShellKind.flag ? (flagDone ? null : ShellKind.flag) : role);
      at++;
    }
    if (assignment != 0) return; // 環境變數之後照樣是命令的位置
    if (subject) {
      subject = false;
      expectIn = true;
    } else {
      expectIn = false;
    }
    if (role == ShellKind.kw) {
      if (bare == 'for' || bare == 'select' || bare == 'case') {
        command = false;
        subject = true;
      } else {
        command = bare != 'in' && bare != 'function';
      }
    } else if (role == ShellKind.cmd) {
      command = _prefixes.contains(bare);
    } else {
      command = false;
    }
    if (at == start) {
      // 沒有讀到任何字（例如單獨的 `$`）：當成一般的字，往前一個。
      push(source[at]);
      at++;
    }
  }

  while (at < length) {
    final ch = source[at];
    if (ch == '\n') {
      push('\n');
      at++;
      command = true;
      // 這一行的 heredoc：內文到只有結束記號的那一行。
      for (final (index, doc) in heredocs.indexed) {
        final body = StringBuffer();
        var closed = false;
        while (at < length) {
          final end = source.indexOf('\n', at);
          final line = source.substring(at, end == -1 ? length : end);
          if ((doc.strip ? line.replaceFirst(_leadingTabs, '') : line) == doc.tag) {
            push(body.toString(), ShellKind.heredoc);
            push(line, ShellKind.op);
            at += line.length;
            closed = true;
            break;
          }
          body.write(end == -1 ? line : '$line\n');
          at = end == -1 ? length : end + 1;
        }
        // 網頁端比較的是否為最後那個物件；record 沒有可比較的身分，改比索引（每個 heredoc 各自建立，結果相同）。
        if (!closed) {
          push(body.toString(), ShellKind.heredoc);
        } else if (at < length && source[at] == '\n' && index != heredocs.length - 1) {
          push('\n');
          at++;
        }
      }
      heredocs = [];
      continue;
    }
    if (ch == ' ' || ch == '\t') {
      var end = at;
      while (end < length && (source[end] == ' ' || source[end] == '\t')) {
        end++;
      }
      push(source.substring(at, end));
      at = end;
      continue;
    }
    // 接續下一行：命令的位置不變。
    if (ch == '\\' && char(at + 1) == '\n') {
      push('\\', ShellKind.op);
      push('\n');
      at += 2;
      continue;
    }
    if (ch == '#' && (at == 0 || _space.hasMatch(source[at - 1]))) {
      final end = source.indexOf('\n', at);
      push(source.substring(at, end == -1 ? length : end), ShellKind.comment);
      at = end == -1 ? length : end;
      continue;
    }
    if (ch == r'$' && char(at + 1) == '(') {
      push(r'$(', ShellKind.op);
      at += 2;
      command = true;
      continue;
    }
    if (ch == '`') {
      push('`', ShellKind.op);
      at++;
      backtick = !backtick;
      command = backtick;
      continue;
    }
    // 檔案代號的重導向：`2>`、`2>&1`、`1>&2`。
    final fd = _fd.firstMatch(source.substring(at, min(length, at + 8)));
    if (fd != null && (at == 0 || _beforeFd.hasMatch(source[at - 1]))) {
      push(fd[0]!, ShellKind.op);
      at += fd[0]!.length;
      continue;
    }
    final op = _operators.where((candidate) => source.startsWith(candidate, at)).firstOrNull;
    if (op != null) {
      push(op, ShellKind.op);
      at += op.length;
      if (_startsCommand.contains(op)) {
        command = true;
      } else if (op == ')') {
        command = false;
      }
      // heredoc 的結束記號（可以加引號）。
      if (op == '<<' || op == '<<-') {
        final tag = _heredocTag.firstMatch(source.substring(at, min(length, at + 128)));
        if (tag != null) {
          push(tag[0]!, ShellKind.op);
          at += tag[0]!.length;
          heredocs.add((tag: tag[2]!, strip: op == '<<-'));
        }
      }
      continue;
    }
    // `{ …; }` 這種一組命令。
    if ((ch == '{' || ch == '}') && (at + 1 >= length || _afterBrace.hasMatch(source[at + 1]))) {
      push(ch, ShellKind.op);
      at++;
      if (ch == '{') command = true;
      continue;
    }
    word();
  }
  flush();
  return out;
}
