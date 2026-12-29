// OpenUI Lang 1.0 圍欄抽取、註解剝離、串流自動閉合與詞法分析。
// 依據 thesysdev/openui（MIT License，Copyright (c) 2011-2024 Thesys Inc.）
// `spec/language.md` 第 1.2–1.4 與第 4 節實作，授權條款見同目錄 LICENSE。

import 'openui_ast.dart';

final RegExp _statementStartRe = RegExp(r'^\s*\$?[A-Za-z_]\w*\s*=(?!=)');
final RegExp _fenceLineRe = RegExp(r'^[ \t]*```[ \t]*([\w.+-]*)[ \t]*(.*?)[ \t]*\r?$');
final RegExp _leadingCommentsRe = RegExp(r'^(\s*(?://|#)[^\n]*\n)+');
final RegExp _eqNotEqEqRe = RegExp(r'^=(?!=)');

String? _openerCode(String tag, String rest) {
  if (_statementStartRe.hasMatch(rest)) return rest;
  if (tag.isNotEmpty && _eqNotEqEqRe.hasMatch(rest)) return '$tag $rest';
  return null;
}

void _scanCodeLine(String line, _FenceScanState state) {
  for (var i = 0; i < line.length; i++) {
    final c = line.codeUnitAt(i);
    if (state.openQuote) {
      if (c == 0x5C /* \ */ ) {
        i++;
      } else if (c == 0x22 /* " */ ) {
        state.openQuote = false;
      }
    } else if (c == 0x22 /* " */ ) {
      state.openQuote = true;
    } else if (c == 0x28 /* ( */ || c == 0x5B /* [ */ || c == 0x7B /* { */ ) {
      state.depth++;
    } else if ((c == 0x29 /* ) */ || c == 0x5D /* ] */ || c == 0x7D /* } */ ) && state.depth > 0) {
      state.depth--;
    }
  }
}

class _FenceScanState {
  bool openQuote = false;
  int depth = 0;
}

bool _startsProgram(String block) {
  final stripped = block.replaceFirst(_leadingCommentsRe, '');
  return _statementStartRe.hasMatch(stripped);
}

/// 依 `spec/language.md` 1.2 從含圍欄的文字抽取程式內容（一致性測試與增量編輯 patch 使用）。
/// 在 Tap-Code 對話中，Markdown 解析器已先行識別 ```` ```openui ````／```` ```openui-lang ```` 圍欄，
/// 卡片渲染入口直接關閉此步驟，確保不解析裸文字與宿主標記行。
String stripOpenUiFences(String input) {
  if (!input.contains('```')) return input;
  final blocks = <String>[];
  final outside = <String>[];
  List<String>? body;
  var script = false;
  final scan = _FenceScanState();

  for (final line in input.split('\n')) {
    final fence = scan.openQuote ? null : _fenceLineRe.firstMatch(line);
    if (fence == null) {
      if (script) continue;
      (body ?? outside).add(line);
      if (scan.openQuote || scan.depth > 0 || body != null || _statementStartRe.hasMatch(line)) {
        _scanCodeLine(line, scan);
      }
      continue;
    }
    scan.depth = 0;
    final tag = fence.group(1) ?? '';
    final rest = fence.group(2) ?? '';
    if (body != null) {
      if (!script) blocks.add(body.join('\n'));
      body = null;
      script = false;
      continue;
    }
    if (rest.contains('```')) continue;
    final code = _openerCode(tag, rest);
    script = tag.toLowerCase() == 'openui-js';
    body = code == null ? <String>[] : <String>[code];
  }
  if (body != null && !script) blocks.add(body.join('\n'));
  if (blocks.any(_startsProgram)) return blocks.join('\n');
  final unfenced = outside.any((l) => _statementStartRe.hasMatch(l));
  return unfenced || blocks.every((b) => b.trim().isEmpty) ? outside.join('\n') : blocks.join('\n');
}

/// 剝離字串外的 `//` 與 `#` 行尾註解（跨行字串內的 `//` 與 `#` 保留原樣）。
String stripOpenUiComments(String input) {
  int? inStr;
  final lines = input.split('\n');
  final out = <String>[];
  for (final line in lines) {
    var cutAt = -1;
    for (var i = 0; i < line.length; i++) {
      final c = line.codeUnitAt(i);
      if (inStr != null) {
        if (c == 0x5C /* \ */ && i + 1 < line.length) {
          i++;
          continue;
        }
        if (c == inStr) inStr = null;
        continue;
      }
      if (c == 0x22 /* " */ || c == 0x27 /* ' */ ) {
        inStr = c;
        continue;
      }
      if (c == 0x2F /* / */ && i + 1 < line.length && line.codeUnitAt(i + 1) == 0x2F) {
        cutAt = i;
        break;
      }
      if (c == 0x23 /* # */ ) {
        cutAt = i;
        break;
      }
    }
    if (cutAt >= 0) {
      out.add(line.substring(0, cutAt).trimRight());
    } else {
      out.add(line);
    }
  }
  return out.join('\n');
}

/// 前處理文字（選用圍欄抽取 + 註解剝離 + 去首尾空白）。
String preprocessOpenUiSource(String input, {bool extractFences = true}) {
  final trimmed = input.trim();
  final body = extractFences ? stripOpenUiFences(trimmed) : trimmed;
  return stripOpenUiComments(body).trim();
}

/// 自動補齊未閉合字串（含截斷於反斜線結尾的跳脫）與括號堆疊，供串流與截斷輸入解析。
({String text, bool wasIncomplete}) autoCloseOpenUi(String input) {
  final stack = <int>[];
  int? inStr;
  var esc = false;

  for (var i = 0; i < input.length; i++) {
    final c = input.codeUnitAt(i);
    if (esc) {
      esc = false;
      continue;
    }
    if (c == 0x5C /* \ */ && inStr != null) {
      esc = true;
      continue;
    }
    if (inStr != null) {
      if (c == inStr) inStr = null;
      continue;
    }
    if (c == 0x22 /* " */ || c == 0x27 /* ' */ ) {
      inStr = c;
      continue;
    }
    if (c == 0x28 /* ( */ || c == 0x5B /* [ */ || c == 0x7B /* { */ ) {
      stack.add(c);
    } else if (c == 0x29 /* ) */ && stack.isNotEmpty && stack.last == 0x28) {
      stack.removeLast();
    } else if (c == 0x5D /* ] */ && stack.isNotEmpty && stack.last == 0x5B) {
      stack.removeLast();
    } else if (c == 0x7D /* } */ && stack.isNotEmpty && stack.last == 0x7B) {
      stack.removeLast();
    }
  }

  final wasIncomplete = inStr != null || stack.isNotEmpty;
  if (!wasIncomplete) return (text: input, wasIncomplete: false);

  final sb = StringBuffer(input);
  if (inStr != null) {
    if (esc) sb.writeCharCode(0x5C);
    sb.writeCharCode(inStr);
  }
  for (var j = stack.length - 1; j >= 0; j--) {
    final open = stack[j];
    sb.writeCharCode(open == 0x28 ? 0x29 : (open == 0x5B ? 0x5D : 0x7D));
  }
  return (text: sb.toString(), wasIncomplete: true);
}

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
bool _isUpper(int c) => c >= 0x41 && c <= 0x5A;
bool _isAlpha(int c) => (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || c == 0x5F;
bool _isIdentPart(int c) => _isAlpha(c) || _isDigit(c);

String _unescapeDoubleQuoted(String rawContent) {
  final sb = StringBuffer();
  final n = rawContent.length;
  var i = 0;
  while (i < n) {
    final c = rawContent.codeUnitAt(i);
    if (c != 0x5C /* \ */ ) {
      sb.writeCharCode(c);
      i++;
      continue;
    }
    i++;
    if (i >= n) break;
    final esc = rawContent.codeUnitAt(i);
    switch (esc) {
      case 0x22: // "
        sb.writeCharCode(0x22);
      case 0x5C: // \
        sb.writeCharCode(0x5C);
      case 0x2F: // /
        sb.writeCharCode(0x2F);
      case 0x62: // b
        sb.writeCharCode(0x08);
      case 0x66: // f
        sb.writeCharCode(0x0C);
      case 0x6E: // n
        sb.writeCharCode(0x0A);
      case 0x72: // r
        sb.writeCharCode(0x0D);
      case 0x74: // t
        sb.writeCharCode(0x09);
      case 0x75: // uXXXX
        if (i + 4 < n) {
          final hex = rawContent.substring(i + 1, i + 5);
          final code = int.tryParse(hex, radix: 16);
          if (code != null) {
            sb.writeCharCode(code);
            i += 5;
            continue;
          }
        }
        sb.write(r'\u');
      default:
        sb.writeCharCode(esc);
    }
    i++;
  }
  return sb.toString();
}

/// 將 OpenUI Lang 源碼轉為記號串流（詞法永不拋出例外，未知字元直接跳過）。
List<OpenUiToken> tokenizeOpenUi(String src) {
  final tokens = <OpenUiToken>[];
  var i = 0;
  final n = src.length;

  while (i < n) {
    while (i < n) {
      final ws = src.codeUnitAt(i);
      if (ws == 0x20 || ws == 0x09 || ws == 0x0D) {
        i++;
      } else {
        break;
      }
    }
    if (i >= n) break;

    final c = src.codeUnitAt(i);

    if (c == 0x0A /* \n */ ) {
      tokens.add(OpenUiToken(OpenUiTokenKind.newline, start: i));
      i++;
      continue;
    }

    switch (c) {
      case 0x28: // (
        tokens.add(const OpenUiToken(OpenUiTokenKind.lParen));
        i++;
        continue;
      case 0x29: // )
        tokens.add(const OpenUiToken(OpenUiTokenKind.rParen));
        i++;
        continue;
      case 0x5B: // [
        tokens.add(const OpenUiToken(OpenUiTokenKind.lBrack));
        i++;
        continue;
      case 0x5D: // ]
        tokens.add(const OpenUiToken(OpenUiTokenKind.rBrack));
        i++;
        continue;
      case 0x7B: // {
        tokens.add(const OpenUiToken(OpenUiTokenKind.lBrace));
        i++;
        continue;
      case 0x7D: // }
        tokens.add(const OpenUiToken(OpenUiTokenKind.rBrace));
        i++;
        continue;
      case 0x2C: // ,
        tokens.add(const OpenUiToken(OpenUiTokenKind.comma));
        i++;
        continue;
      case 0x3A: // :
        tokens.add(const OpenUiToken(OpenUiTokenKind.colon));
        i++;
        continue;
      case 0x3D: // = or ==
        if (i + 1 < n && src.codeUnitAt(i + 1) == 0x3D) {
          tokens.add(const OpenUiToken(OpenUiTokenKind.eqEq));
          i += 2;
        } else {
          tokens.add(const OpenUiToken(OpenUiTokenKind.equals));
          i++;
        }
        continue;
      case 0x21: // ! or !=
        if (i + 1 < n && src.codeUnitAt(i + 1) == 0x3D) {
          tokens.add(const OpenUiToken(OpenUiTokenKind.notEq));
          i += 2;
        } else {
          tokens.add(const OpenUiToken(OpenUiTokenKind.notOp));
          i++;
        }
        continue;
      case 0x3E: // > or >=
        if (i + 1 < n && src.codeUnitAt(i + 1) == 0x3D) {
          tokens.add(const OpenUiToken(OpenUiTokenKind.greaterEq));
          i += 2;
        } else {
          tokens.add(const OpenUiToken(OpenUiTokenKind.greater));
          i++;
        }
        continue;
      case 0x3C: // < or <=
        if (i + 1 < n && src.codeUnitAt(i + 1) == 0x3D) {
          tokens.add(const OpenUiToken(OpenUiTokenKind.lessEq));
          i += 2;
        } else {
          tokens.add(const OpenUiToken(OpenUiTokenKind.less));
          i++;
        }
        continue;
      case 0x26: // & or &&
        i += (i + 1 < n && src.codeUnitAt(i + 1) == 0x26) ? 2 : 1;
        tokens.add(const OpenUiToken(OpenUiTokenKind.andOp));
        continue;
      case 0x7C: // | or ||
        i += (i + 1 < n && src.codeUnitAt(i + 1) == 0x7C) ? 2 : 1;
        tokens.add(const OpenUiToken(OpenUiTokenKind.orOp));
        continue;
      case 0x2E: // .
        tokens.add(const OpenUiToken(OpenUiTokenKind.dot));
        i++;
        continue;
      case 0x3F: // ?
        tokens.add(const OpenUiToken(OpenUiTokenKind.question));
        i++;
        continue;
      case 0x2B: // +
        tokens.add(const OpenUiToken(OpenUiTokenKind.plus));
        i++;
        continue;
      case 0x2A: // *
        tokens.add(const OpenUiToken(OpenUiTokenKind.star));
        i++;
        continue;
      case 0x25: // %
        tokens.add(const OpenUiToken(OpenUiTokenKind.percent));
        i++;
        continue;
    }

    // 行內註解（若呼叫端未先 stripComments 仍能安全跳過）。
    if (c == 0x23 /* # */ || (c == 0x2F /* / */ && i + 1 < n && src.codeUnitAt(i + 1) == 0x2F)) {
      while (i < n && src.codeUnitAt(i) != 0x0A) {
        i++;
      }
      continue;
    }
    if (c == 0x2F /* / */ ) {
      tokens.add(const OpenUiToken(OpenUiTokenKind.slash));
      i++;
      continue;
    }

    // 雙引號字串
    if (c == 0x22 /* " */ ) {
      i++;
      final contentStart = i;
      var contentEnd = n;
      while (i < n) {
        final sc = src.codeUnitAt(i);
        if (sc == 0x5C /* \ */ ) {
          i += 2;
        } else if (sc == 0x22 /* " */ ) {
          contentEnd = i;
          i++;
          break;
        } else {
          i++;
        }
      }
      if (contentEnd > n) contentEnd = n;
      final rawInner = src.substring(contentStart, contentEnd);
      tokens.add(OpenUiToken(OpenUiTokenKind.str, value: _unescapeDoubleQuoted(rawInner)));
      continue;
    }

    // 單引號字串
    if (c == 0x27 /* ' */ ) {
      i++;
      final sb = StringBuffer();
      while (i < n) {
        final sc = src.codeUnitAt(i);
        if (sc == 0x5C /* \ */ ) {
          i++;
          if (i < n) {
            final esc = src.codeUnitAt(i);
            if (esc == 0x27) {
              sb.writeCharCode(0x27);
            } else if (esc == 0x5C) {
              sb.writeCharCode(0x5C);
            } else if (esc == 0x6E) {
              sb.writeCharCode(0x0A);
            } else if (esc == 0x74) {
              sb.writeCharCode(0x09);
            } else {
              sb.writeCharCode(esc);
            }
            i++;
          }
        } else if (sc == 0x27 /* ' */ ) {
          i++;
          break;
        } else {
          sb.writeCharCode(sc);
          i++;
        }
      }
      tokens.add(OpenUiToken(OpenUiTokenKind.str, value: sb.toString()));
      continue;
    }

    // 減號：前一個記號不是值且後接數字時視為負數字面量，否則視為減法或一元負號運算子。
    if (c == 0x2D /* - */ ) {
      final prev = tokens.isEmpty ? null : tokens.last.kind;
      final afterValue = switch (prev) {
        OpenUiTokenKind.numLit ||
        OpenUiTokenKind.str ||
        OpenUiTokenKind.ident ||
        OpenUiTokenKind.typeName ||
        OpenUiTokenKind.rParen ||
        OpenUiTokenKind.rBrack ||
        OpenUiTokenKind.trueKw ||
        OpenUiTokenKind.falseKw ||
        OpenUiTokenKind.nullKw ||
        OpenUiTokenKind.stateVar ||
        OpenUiTokenKind.builtinCall => true,
        _ => false,
      };
      if (!afterValue && i + 1 < n && _isDigit(src.codeUnitAt(i + 1))) {
        // 交由下方數字字面量分支處理
      } else {
        tokens.add(const OpenUiToken(OpenUiTokenKind.minus));
        i++;
        continue;
      }
    }

    // 數字字面量
    if (_isDigit(c) || (c == 0x2D && i + 1 < n && _isDigit(src.codeUnitAt(i + 1)))) {
      final start = i;
      if (src.codeUnitAt(i) == 0x2D) i++;
      while (i < n && _isDigit(src.codeUnitAt(i))) {
        i++;
      }
      if (i + 1 < n && src.codeUnitAt(i) == 0x2E /* . */ && _isDigit(src.codeUnitAt(i + 1))) {
        i++;
        while (i < n && _isDigit(src.codeUnitAt(i))) {
          i++;
        }
      }
      if (i < n && (src.codeUnitAt(i) == 0x65 /* e */ || src.codeUnitAt(i) == 0x45 /* E */ )) {
        i++;
        if (i < n && (src.codeUnitAt(i) == 0x2B || src.codeUnitAt(i) == 0x2D)) i++;
        while (i < n && _isDigit(src.codeUnitAt(i))) {
          i++;
        }
      }
      final slice = src.substring(start, i);
      final parsed = num.tryParse(slice);
      final num val = parsed == null ? double.nan : normalizeOpenUiNum(parsed);
      tokens.add(OpenUiToken(OpenUiTokenKind.numLit, value: val, raw: slice));
      continue;
    }

    // `$variable` 狀態變數
    if (c == 0x24 /* $ */ && i + 1 < n && _isAlpha(src.codeUnitAt(i + 1))) {
      final start = i;
      i++;
      while (i < n && _isIdentPart(src.codeUnitAt(i))) {
        i++;
      }
      tokens.add(OpenUiToken(OpenUiTokenKind.stateVar, value: src.substring(start, i), start: start));
      continue;
    }

    // 關鍵字或識別字
    if (_isAlpha(c)) {
      final start = i;
      while (i < n && _isIdentPart(src.codeUnitAt(i))) {
        i++;
      }
      final word = src.substring(start, i);
      if (word == 'true') {
        tokens.add(const OpenUiToken(OpenUiTokenKind.trueKw));
      } else if (word == 'false') {
        tokens.add(const OpenUiToken(OpenUiTokenKind.falseKw));
      } else if (word == 'null') {
        tokens.add(const OpenUiToken(OpenUiTokenKind.nullKw));
      } else {
        final kind = _isUpper(c) ? OpenUiTokenKind.typeName : OpenUiTokenKind.ident;
        tokens.add(OpenUiToken(kind, value: word, start: start));
      }
      continue;
    }

    // `@Name` 內建／自訂函式／動作呼叫
    if (c == 0x40 /* @ */ && i + 1 < n && _isAlpha(src.codeUnitAt(i + 1))) {
      i++;
      final start = i;
      while (i < n && _isIdentPart(src.codeUnitAt(i))) {
        i++;
      }
      tokens.add(OpenUiToken(OpenUiTokenKind.builtinCall, value: src.substring(start, i)));
      continue;
    }

    i++;
  }

  tokens.add(OpenUiToken(OpenUiTokenKind.eof, start: n));
  return tokens;
}

/// 將記號流依深度 0 換行（與跨行三元運算子規則）切分為原始陳述式。
List<OpenUiRawStmt> splitOpenUiStatements(List<OpenUiToken> tokens) {
  final stmts = <OpenUiRawStmt>[];
  var pos = 0;

  while (pos < tokens.length) {
    while (pos < tokens.length && tokens[pos].kind == OpenUiTokenKind.newline) {
      pos++;
    }
    if (pos >= tokens.length || tokens[pos].kind == OpenUiTokenKind.eof) break;

    final tok = tokens[pos];
    if (tok.kind != OpenUiTokenKind.ident &&
        tok.kind != OpenUiTokenKind.typeName &&
        tok.kind != OpenUiTokenKind.stateVar) {
      while (pos < tokens.length &&
          tokens[pos].kind != OpenUiTokenKind.newline &&
          tokens[pos].kind != OpenUiTokenKind.eof) {
        pos++;
      }
      continue;
    }
    final id = tok.value! as String;
    final idKind = tok.kind;
    pos++;

    if (pos >= tokens.length || tokens[pos].kind != OpenUiTokenKind.equals) {
      while (pos < tokens.length &&
          tokens[pos].kind != OpenUiTokenKind.newline &&
          tokens[pos].kind != OpenUiTokenKind.eof) {
        pos++;
      }
      continue;
    }
    pos++;

    final expr = <OpenUiToken>[];
    var depth = 0;
    var ternaryDepth = 0;
    while (pos < tokens.length && tokens[pos].kind != OpenUiTokenKind.eof) {
      final tt = tokens[pos].kind;
      if (tt == OpenUiTokenKind.newline && depth <= 0 && ternaryDepth <= 0) {
        var peek = pos + 1;
        while (peek < tokens.length && tokens[peek].kind == OpenUiTokenKind.newline) {
          peek++;
        }
        final nextKind = peek < tokens.length ? tokens[peek].kind : OpenUiTokenKind.eof;
        if (nextKind == OpenUiTokenKind.question || (nextKind == OpenUiTokenKind.colon && ternaryDepth > 0)) {
          pos++;
          continue;
        }
        break;
      }
      if (tt == OpenUiTokenKind.newline) {
        pos++;
        continue;
      }
      if (tt == OpenUiTokenKind.lParen || tt == OpenUiTokenKind.lBrack || tt == OpenUiTokenKind.lBrace) {
        depth++;
      } else if ((tt == OpenUiTokenKind.rParen || tt == OpenUiTokenKind.rBrack || tt == OpenUiTokenKind.rBrace) &&
          depth > 0) {
        depth--;
      } else if (tt == OpenUiTokenKind.question && depth == 0) {
        ternaryDepth++;
      } else if (tt == OpenUiTokenKind.colon && depth == 0 && ternaryDepth > 0) {
        ternaryDepth--;
      }
      expr.add(tokens[pos++]);
    }

    if (expr.isNotEmpty) {
      stmts.add(
        OpenUiRawStmt(
          id: id,
          idKind: idKind,
          tokens: expr,
          start: tok.start,
          end: pos < tokens.length ? tokens[pos].start : null,
        ),
      );
    }
  }

  return stmts;
}
