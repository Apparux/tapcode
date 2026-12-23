// 搬自 web/src/shell.test.ts：同一批案例、同樣的預期值。網頁端的種類是字串，這裡是 ShellKind（`var` 寫成 variable）。
// 字串照原文的引號與跳脫，只把 `$` 寫成 `\$`（Dart 的字串會把 `$` 當成內插）；網頁端唯一的反引號字串寫成單引號字串。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/shell.dart';

/// 把有上色的片段列出來（一般的字不列），方便比對。Dart 的 trim 比 JS 多去掉 U+0085，這裡的片段只有 ASCII 的空白，
/// 結果相同。
List<(ShellKind, String)> marked(String source) =>
    tokenizeShell(source)
        .where((token) => token.kind != null)
        .map((token) => (token.kind!, token.text.trim()))
        .toList();

void main() {
  group('shell 命令上色', () {
    test('切出來的片段接起來跟原文一樣', () {
      for (final source in [
        'ls -la /tmp | grep foo && echo "done"',
        "cat > a.txt <<'EOF'\nhello \$x\n  EOF not yet\nEOF\necho ok",
        'echo "unterminated',
        'printf \'%s\\n\' "\$(date +%s)" `whoami` 2>&1 | tee -a log',
        'a=1 b=\$((a+1)) env C=3 node -e "x" ; ( cd x && make ) || true # done',
        '\\\n\$\n{ echo; }\nfor f in *.ts; do echo \$f; done',
        'echo "\$f: \$(wc -l < "\$f")" "\${HOME}/x" "\\\$y" "\$"',
      ]) {
        expect(tokenizeShell(source).map((token) => token.text).join(), source);
      }
    });

    test('命令、旗標、字串、管線', () {
      expect(marked('ls -la /tmp | grep foo && echo "done"'), [
        (ShellKind.cmd, 'ls'),
        (ShellKind.flag, '-la'),
        (ShellKind.op, '|'),
        (ShellKind.cmd, 'grep'),
        (ShellKind.op, '&&'),
        (ShellKind.cmd, 'echo'),
        (ShellKind.str, '"done"'),
      ]);
    });

    test('前置的環境變數與 sudo 之後照樣是命令；旗標的值不算旗標', () {
      expect(marked('FOO=1 sudo npm run build --mode=prod'), [
        (ShellKind.env, 'FOO='),
        (ShellKind.cmd, 'sudo'),
        (ShellKind.cmd, 'npm'),
        (ShellKind.flag, '--mode='),
      ]);
      expect(marked('git commit -m "fix: bug" --author=\'me\''), [
        (ShellKind.cmd, 'git'),
        (ShellKind.flag, '-m'),
        (ShellKind.str, '"fix: bug"'),
        (ShellKind.flag, '--author='),
        (ShellKind.str, "'me'"),
      ]);
    });

    test('heredoc 的內文一整段，結束記號之後回到命令', () {
      expect(marked("cat > a.txt <<'EOF'\nhello \$x\nEOF\necho ok"), [
        (ShellKind.cmd, 'cat'),
        (ShellKind.op, '>'),
        (ShellKind.op, "<<'EOF'"),
        (ShellKind.heredoc, 'hello \$x'),
        (ShellKind.op, 'EOF'),
        (ShellKind.cmd, 'echo'),
      ]);
    });

    test('變數、命令替換、檔案代號的重導向、註解、關鍵字、接續下一行', () {
      expect(marked('echo \$HOME \${PATH} \$(date +%s) 2>&1 # now'), [
        (ShellKind.cmd, 'echo'),
        (ShellKind.variable, '\$HOME'),
        (ShellKind.variable, '\${PATH}'),
        (ShellKind.op, '\$('),
        (ShellKind.cmd, 'date'),
        (ShellKind.op, ')'),
        (ShellKind.op, '2>&1'),
        (ShellKind.comment, '# now'),
      ]);
      expect(marked('for f in *.ts; do echo \$f; done'), [
        (ShellKind.kw, 'for'),
        (ShellKind.kw, 'in'),
        (ShellKind.op, ';'),
        (ShellKind.kw, 'do'),
        (ShellKind.cmd, 'echo'),
        (ShellKind.variable, '\$f'),
        (ShellKind.op, ';'),
        (ShellKind.kw, 'done'),
      ]);
      expect(marked('cargo test \\\n  --all'), [
        (ShellKind.cmd, 'cargo'),
        (ShellKind.op, '\\'),
        (ShellKind.flag, '--all'),
      ]);
    });

    test('雙引號裡的變數另外標出來，`\$(…)` 與跳脫的 `\\\$` 留在字串裡', () {
      expect(marked('echo "\$f: \$(wc -l)" "\${HOME}/x" "\\\$y"'), [
        (ShellKind.cmd, 'echo'),
        (ShellKind.str, '"'),
        (ShellKind.variable, '\$f'),
        (ShellKind.str, ': \$(wc -l)"'),
        (ShellKind.str, '"'),
        (ShellKind.variable, '\${HOME}'),
        (ShellKind.str, '/x"'),
        (ShellKind.str, '"\\\$y"'),
      ]);
    });
  });
}
