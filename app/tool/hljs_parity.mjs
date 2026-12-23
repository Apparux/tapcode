// 「代码高亮」的 Dart 版（lib/plugins/code_highlight/：re_highlight 搬的 highlight.js 11.9，dart、java、perl、swift、
// typescript 換成 tool/hljs_dart.mjs 照 11.12 產生的規則）跟網頁端插件（highlight.js，plugins/default/code-highlight 的
// package.json）逐種語言比：每種語言一段樣本，用網頁端插件那一版 highlight.js 上色，寫進 test/fixtures/hljs_parity.json；
// test/plugins/code_highlight_parity_test.dart 用 Dart 版上色同一段、比 HTML。那五種的樣本另外帶 11.9 與 11.12 上色不同的
// 段落（Future、void、$x、: View、參數名稱…），規則沒換成 11.12 時比對就不過。
// highlight.js 升級或樣本改了重跑：
//   NODE_PATH=<有 highlight.js 的 node_modules> node app/tool/hljs_parity.mjs
import { createRequire } from 'node:module';
import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const repo = join(here, '../..');
const require = createRequire(join(process.env.NODE_PATH ?? join(repo, 'node_modules'), 'x.js'));
const hljs = require('highlight.js/lib/core');
const { version } = require('highlight.js/package.json');

const samples = {
  bash: 'for f in *.log; do\n  echo "$f: ${#f}" | grep -v \'^#\' > /dev/null  # 注释\ndone\nexport PATH="$HOME/bin:$PATH"',
  c: '#include <stdio.h>\nint main(void) {\n  printf("%d\\n", 42); /* c */\n  return 0;\n}',
  cpp: 'template <typename T>\nclass Box : public Base {\n public:\n  std::vector<T> items{};\n  auto size() const -> size_t { return items.size(); }\n};',
  csharp: 'public async Task<int> Run(string name) {\n  var x = $"hi {name}"; // c\n  return await Task.FromResult(1);\n}',
  css: '.button:hover > span::before {\n  color: #fff !important;\n  margin: 0 calc(1rem + 2px);\n}\n@media (max-width: 600px) { a { b: c } }',
  dart:
    "import 'dart:io';\n\n@override\nFuture<void> main() async {\n  final name = 'a\${b}';\n  print(name); // c\n}\n" +
    'class Box<T> extends Base implements Comparable<Box<T>> {\n  static const limit = 1_000_000;\n  final List<T> items = [];\n' +
    '  int get size => items.length;\n  Stream<int> count() async* { yield 0x1F; }\n}',
  diff: '--- a/x.ts\n+++ b/x.ts\n@@ -1,3 +1,3 @@\n context\n-old line\n+new line',
  dockerfile: 'FROM node:22-alpine AS build\nRUN npm ci && npm run build\nCOPY --from=build /app /srv\nENV PORT=3000\nCMD ["node", "server.js"]',
  elixir: 'defmodule Greeter do\n  @moduledoc "hi"\n  def hello(name) when is_binary(name), do: "Hello #{name}"\nend',
  go: 'package main\n\nimport "fmt"\n\nfunc main() {\n\tx := map[string]int{"a": 1} // c\n\tfmt.Println(x, true, nil)\n}',
  graphql: 'query User($id: ID!) {\n  user(id: $id) { name ...Fields @include(if: true) }\n}',
  haskell: 'module Main where\n\nmain :: IO ()\nmain = do\n  let xs = [1..10] -- c\n  print (sum xs)',
  ini: '[server]\nhost = "0.0.0.0"\nport = 8080\n; comment\nenabled = true',
  java:
    '@Override\npublic static void main(String[] args) throws Exception {\n  List<String> xs = new ArrayList<>(); // c\n  System.out.println("x" + 1);\n}\n' +
    'private Map<String, List<Integer>> index = new HashMap<>();\nint[][] grid = new int[3][3];\n' +
    'static <T extends Comparable<? super T>> T max(List<? extends T> xs) { return xs.get(0); }\n' +
    'String kind = switch (n) { case 1 -> "one"; default -> "many"; };',
  javascript: "const s = `a${b}c`;\nclass A extends B {\n  async go() { return await fetch('/x'); } // c\n}\n/re[gex]+/g.test(s);",
  json: '{\n  "name": "tap",\n  "version": 2,\n  "ok": true,\n  "list": [null, 1.5]\n}',
  kotlin: 'data class User(val name: String) {\n  fun greet() = "Hi $name" // c\n}\nval x: Int? = null',
  latex: '\\documentclass{article}\n\\begin{document}\nHello $x^2$ % c\n\\section{Intro}\n\\end{document}',
  lua: 'local function add(a, b)\n  return a + b -- c\nend\nprint(add(1, 2), "x")',
  makefile: 'CC := gcc\nall: main.o\n\t$(CC) -o app main.o  # c\n.PHONY: all',
  markdown: '# 标题\n\n- **粗** and *斜* `code`\n\n```js\nlet a = 1\n```\n\n[link](http://x.y)',
  nginx: 'server {\n  listen 443 ssl;\n  location /api/ {\n    proxy_pass http://127.0.0.1:3001; # c\n  }\n}',
  objectivec: '#import <Foundation/Foundation.h>\n@interface A : NSObject\n- (void)run:(NSString *)name;\n@end',
  perl:
    'my $x = "hi";\nforeach my $i (1..3) { print "$i\\n"; } # c\nmy @a = qw(a b);\n' +
    'use v5.38;\nclass Point 1.0 {\n  field $x :param = 0;\n  method norm :lvalue ($y) { return sqrt($x ** 2 + .5); }\n}\n' +
    'my $mask = 0b1010 | 0x1F;',
  php: '<?php\nfunction greet(string $name): string {\n  return "Hi {$name}"; // c\n}\n$x = [1, 2];',
  powershell: 'Get-ChildItem -Path $env:HOME | Where-Object { $_.Length -gt 1KB } # c\n$x = @{ a = 1 }',
  protobuf: 'syntax = "proto3";\nmessage User {\n  string name = 1; // c\n  repeated int32 ids = 2;\n}',
  python: '@dataclass\nclass User(Base):\n    def greet(self, name: str = "x") -> str:\n        return f"hi {name}"  # c\nprint(True, None, 0x1f)',
  r: 'x <- c(1, 2, 3) # c\nf <- function(a, b = TRUE) {\n  paste("x", a)\n}',
  ruby: 'class User < Base\n  attr_reader :name\n  def greet = "Hi #{name}" # c\nend\nputs [1, 2].map { |x| x * 2 }',
  rust: 'use std::io;\n\n#[derive(Debug)]\nstruct A<T> { x: Vec<T> }\nfn main() -> Result<(), io::Error> {\n    let s = "x"; // c\n    println!("{}", s);\n    Ok(())\n}',
  scala: 'object Main extends App {\n  case class P(x: Int)\n  val xs = List(1, 2).map(_ * 2) // c\n  println(s"$xs")\n}',
  scss: '$brand: #5e56de;\n.card {\n  &:hover { color: darken($brand, 10%); }\n  @include media(sm) { padding: 0; }\n}',
  shell: '$ npm install\nadded 12 packages in 2s\n$ echo "done"\ndone',
  sql: "SELECT u.name, COUNT(*) AS n\nFROM users u -- c\nWHERE u.created_at > '2026-01-01' AND u.id IN (1, 2)\nGROUP BY u.name;",
  swift:
    'import SwiftUI\n\nstruct ContentView: View {\n  @State private var n = 0 // c\n  var body: some View { Text("Hi \\(n)") }\n}\n' +
    'final class Store<Item: Hashable>: ObservableObject, Sendable {\n  class func make() -> Store { Store() }\n' +
    '  class var shared: Store { make() }\n  @MainActor func load() async throws {}\n  package let id = 1\n}',
  typescript:
    'export function login(name: string) {\n  const message = \'这一行很长\';\n  return name.trim();\n}\ninterface A<T> extends B { x?: T }\ntype U = A<number> | null;\n' +
    "namespace Shop.Models { export const namespace = 'x'; }\nconst config = { port: 3000, host: 'a' } satisfies Config;\n" +
    'class Cart {\n  constructor(private readonly items: Item[], total?: number) {}\n' +
    '  add(item: Item, qty = 1): void { self.postMessage(item); }\n}\nawait using res = await open(path);',
  xml: '<!DOCTYPE html>\n<html lang="zh">\n  <!-- c -->\n  <style>a { color: red }</style>\n  <script>let x = 1</script>\n  <p class="x">&amp; hi</p>\n</html>',
  yaml: 'name: CI\non:\n  push:\n    branches: [main] # c\njobs:\n  build:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo "hi"',
};

const out = [];
for (const [language, code] of Object.entries(samples)) {
  hljs.registerLanguage(language, require(`highlight.js/lib/languages/${language}`));
}
for (const [language, code] of Object.entries(samples)) {
  out.push({ language, code, html: hljs.highlight(code, { language, ignoreIllegals: true }).value });
}
const file = join(here, '../test/fixtures/hljs_parity.json');
writeFileSync(file, `${JSON.stringify({ version, samples: out }, null, 1)}\n`);
console.log(`highlight.js ${version}：${out.length} 種語言寫進 ${file}`);
