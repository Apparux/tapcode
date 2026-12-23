// 產生的檔案，不要手改：由 app/tool/hljs_dart.mjs 從 highlight.js 11.12.0 的 lib/languages/dart.js 產生，
// 給「代码高亮」的 Dart 版蓋過 re_highlight 裡 highlight.js 11.9 的那一份（lib/plugins/code_highlight/highlight.dart）。
//
// 語法規則出自 highlight.js（https://github.com/highlightjs/highlight.js），原檔的說明：
//   Language: Dart
//   Requires: markdown.js
//   Author: Maxim Dikun <dikmax@gmail.com>
//   Description: Dart a modern, object-oriented language developed by Google. For more information see https://www.dartlang.org/
//   Website: https://dart.dev
//   Category: scripting
//
// highlight.js 的授權：
//   BSD 3-Clause License
//
//   Copyright (c) 2006, Ivan Sagalaev.
//   All rights reserved.
//
//   Redistribution and use in source and binary forms, with or without
//   modification, are permitted provided that the following conditions are met:
//
//   * Redistributions of source code must retain the above copyright notice, this
//     list of conditions and the following disclaimer.
//
//   * Redistributions in binary form must reproduce the above copyright notice,
//     this list of conditions and the following disclaimer in the documentation
//     and/or other materials provided with the distribution.
//
//   * Neither the name of the copyright holder nor the names of its
//     contributors may be used to endorse or promote products derived from
//     this software without specific prior written permission.
//
//   THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
//   AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
//   IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
//   DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
//   FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
//   DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
//   SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
//   CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
//   OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
//   OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

import 'package:re_highlight/re_highlight.dart';

final langDart = Mode(
  refs: {
    '~contains~0': Mode(
      className: 'string',
      variants: <Mode>[
        Mode(begin: "r'''", end: "'''"),
        Mode(begin: "r\"\"\"", end: "\"\"\""),
        Mode(begin: "r'", end: "'", illegal: "\\n"),
        Mode(begin: "r\"", end: "\"", illegal: "\\n"),
        Mode(
          begin: "'''",
          end: "'''",
          contains: <Mode>[
            BACKSLASH_ESCAPE,
            Mode(
              className: 'subst',
              variants: <Mode>[Mode(begin: "\\\$[A-Za-z0-9_]+")],
            ),
            Mode(
              className: 'subst',
              variants: <Mode>[Mode(begin: "\\\$\\{", end: "\\}")],
              keywords: "true false null this is new super",
              contains: <Mode>[
                Mode(
                  className: 'number',
                  relevance: 0,
                  variants: <Mode>[
                    Mode(match: "\\b[0-9][0-9_]*(\\.[0-9][0-9_]*)?([eE][+-]?[0-9][0-9_]*)?\\b"),
                    Mode(match: "\\b0[xX][0-9A-Fa-f][0-9A-Fa-f_]*\\b"),
                  ],
                ),
                Mode(ref: '~contains~0'),
              ],
            ),
          ],
        ),
        Mode(
          begin: "\"\"\"",
          end: "\"\"\"",
          contains: <Mode>[
            BACKSLASH_ESCAPE,
            Mode(ref: '~contains~0~variants~4~contains~1'),
            Mode(ref: '~contains~0~variants~4~contains~2'),
          ],
        ),
        Mode(
          begin: "'",
          end: "'",
          illegal: "\\n",
          contains: <Mode>[
            BACKSLASH_ESCAPE,
            Mode(ref: '~contains~0~variants~4~contains~1'),
            Mode(ref: '~contains~0~variants~4~contains~2'),
          ],
        ),
        Mode(
          begin: "\"",
          end: "\"",
          illegal: "\\n",
          contains: <Mode>[
            BACKSLASH_ESCAPE,
            Mode(ref: '~contains~0~variants~4~contains~1'),
            Mode(ref: '~contains~0~variants~4~contains~2'),
          ],
        ),
      ],
    ),
    '~contains~0~variants~4~contains~1': Mode(
      className: 'subst',
      variants: <Mode>[Mode(begin: "\\\$[A-Za-z0-9_]+")],
    ),
    '~contains~0~variants~4~contains~2': Mode(
      className: 'subst',
      variants: <Mode>[Mode(begin: "\\\$\\{", end: "\\}")],
      keywords: "true false null this is new super",
      contains: <Mode>[
        Mode(
          className: 'number',
          relevance: 0,
          variants: <Mode>[
            Mode(match: "\\b[0-9][0-9_]*(\\.[0-9][0-9_]*)?([eE][+-]?[0-9][0-9_]*)?\\b"),
            Mode(match: "\\b0[xX][0-9A-Fa-f][0-9A-Fa-f_]*\\b"),
          ],
        ),
        Mode(ref: '~contains~0'),
      ],
    ),
    '~contains~0~variants~4~contains~2~contains~0': Mode(
      className: 'number',
      relevance: 0,
      variants: <Mode>[
        Mode(match: "\\b[0-9][0-9_]*(\\.[0-9][0-9_]*)?([eE][+-]?[0-9][0-9_]*)?\\b"),
        Mode(match: "\\b0[xX][0-9A-Fa-f][0-9A-Fa-f_]*\\b"),
      ],
    ),
  },
  name: "Dart",
  keywords: {
    "keyword": [
      "abstract",
      "as",
      "assert",
      "async",
      "await",
      "base",
      "break",
      "case",
      "catch",
      "class",
      "const",
      "continue",
      "covariant",
      "default",
      "deferred",
      "do",
      "dynamic",
      "else",
      "enum",
      "export",
      "extends",
      "extension",
      "external",
      "factory",
      "false",
      "final",
      "finally",
      "for",
      "Function",
      "get",
      "hide",
      "if",
      "implements",
      "import",
      "in",
      "interface",
      "is",
      "late",
      "library",
      "mixin",
      "new",
      "null",
      "on",
      "operator",
      "part",
      "required",
      "rethrow",
      "return",
      "sealed",
      "set",
      "show",
      "static",
      "super",
      "switch",
      "sync",
      "this",
      "throw",
      "true",
      "try",
      "typedef",
      "var",
      "void",
      "when",
      "while",
      "with",
      "yield",
    ],
    "built_in": [
      "Comparable",
      "DateTime",
      "Duration",
      "Function",
      "Iterable",
      "Iterator",
      "List",
      "Map",
      "Match",
      "Object",
      "Pattern",
      "RegExp",
      "Set",
      "Stopwatch",
      "String",
      "StringBuffer",
      "StringSink",
      "Symbol",
      "Type",
      "Uri",
      "bool",
      "double",
      "int",
      "num",
      "Element",
      "ElementList",
      "Comparable?",
      "DateTime?",
      "Duration?",
      "Function?",
      "Iterable?",
      "Iterator?",
      "List?",
      "Map?",
      "Match?",
      "Object?",
      "Pattern?",
      "RegExp?",
      "Set?",
      "Stopwatch?",
      "String?",
      "StringBuffer?",
      "StringSink?",
      "Symbol?",
      "Type?",
      "Uri?",
      "bool?",
      "double?",
      "int?",
      "num?",
      "Element?",
      "ElementList?",
      "Never",
      "Null",
      "dynamic",
      "print",
      "document",
      "querySelector",
      "querySelectorAll",
      "window",
    ],
    "\$pattern": "[A-Za-z][A-Za-z0-9_]*\\??",
  },
  contains: <Mode>[
    Mode(ref: '~contains~0'),
    Mode(
      scope: 'comment',
      begin: "\\/\\*\\*(?!\\/)",
      end: "\\*\\/",
      contains: <Mode>[
        Mode(
          scope: 'doctag',
          begin: "[ ]*(?=(TODO|FIXME|NOTE|BUG|OPTIMIZE|HACK|XXX):)",
          end: "(TODO|FIXME|NOTE|BUG|OPTIMIZE|HACK|XXX):",
          excludeBegin: true,
          relevance: 0,
        ),
        Mode(
          begin: "[ ]+((?:I|a|is|so|us|to|at|if|in|it|on|[A-Za-z]+['](d|ve|re|ll|t|s|n)|[A-Za-z]+[-][a-z]+|[A-Za-z][a-z]{2,})[.]?[:]?([.][ ]|[ ])){3}",
        ),
      ],
      subLanguage: "markdown",
      relevance: 0,
    ),
    Mode(
      scope: 'comment',
      begin: "\\/{3,} ?",
      end: "\$",
      contains: <Mode>[
        Mode(subLanguage: "markdown", begin: ".", end: "\$", relevance: 0),
        Mode(
          scope: 'doctag',
          begin: "[ ]*(?=(TODO|FIXME|NOTE|BUG|OPTIMIZE|HACK|XXX):)",
          end: "(TODO|FIXME|NOTE|BUG|OPTIMIZE|HACK|XXX):",
          excludeBegin: true,
          relevance: 0,
        ),
        Mode(
          begin: "[ ]+((?:I|a|is|so|us|to|at|if|in|it|on|[A-Za-z]+['](d|ve|re|ll|t|s|n)|[A-Za-z]+[-][a-z]+|[A-Za-z][a-z]{2,})[.]?[:]?([.][ ]|[ ])){3}",
        ),
      ],
    ),
    C_LINE_COMMENT_MODE,
    C_BLOCK_COMMENT_MODE,
    Mode(
      className: 'class',
      beginKeywords: "class interface",
      end: "\\{",
      excludeEnd: true,
      contains: <Mode>[
        Mode(beginKeywords: "extends implements"),
        UNDERSCORE_TITLE_MODE,
      ],
    ),
    Mode(match: "\\b_?(?:(?:[A-Z]+[a-z0-9]+)+|(?:[A-Z]+[a-z0-9]+)+[A-Z]+)(?![A-Za-z0-9_])", scope: 'title.class'),
    Mode(match: "\\b(?!(?:assert|catch|for|if|switch|while)\\b)[a-z_][A-Za-z0-9_]*(?=\\()", scope: 'title.function'),
    Mode(ref: '~contains~0~variants~4~contains~2~contains~0'),
    Mode(className: 'meta', begin: "@[A-Za-z]+"),
  ],
);
