// OpenUI Lang 1.0 Pratt 優先級表達式解析、JSON Schema 編譯、單趟具現化、串流增量解析、增量編輯合併與反向序列化。
// 依據 thesysdev/openui（MIT License，Copyright (c) 2011-2024 Thesys Inc.）
// `spec/language.md` 第 1.5–2.4、4、7、8、9 節實作，授權條款見同目錄 LICENSE。

import 'dart:convert';
import 'dart:math' as math;

import 'openui_ast.dart';
import 'openui_eval.dart';
import 'openui_lexer.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Pratt 表達式優先級解析器（第 1.5、1.6 節）
// ─────────────────────────────────────────────────────────────────────────────

const int _precTernary = 1;
const int _precOr = 2;
const int _precAnd = 3;
const int _precEq = 4;
const int _precCmp = 5;
const int _precAdd = 6;
const int _precMul = 7;
const int _precUnary = 8;
const int _precMember = 9;

String _tokenKeyString(OpenUiToken tok) {
  final v = tok.value;
  if (v is num) return openUiNumToString(v);
  return '$v';
}

OpenUiAst parseOpenUiExpression(List<OpenUiToken> tokens) {
  var pos = 0;

  OpenUiToken cur() => pos < tokens.length ? tokens[pos] : const OpenUiToken(OpenUiTokenKind.eof);
  OpenUiToken adv() {
    final tok = cur();
    pos++;
    return tok;
  }

  void eat(OpenUiTokenKind kind) {
    if (cur().kind == kind) pos++;
  }

  int infixPrec(OpenUiToken tok) => switch (tok.kind) {
    OpenUiTokenKind.question => _precTernary,
    OpenUiTokenKind.orOp => _precOr,
    OpenUiTokenKind.andOp => _precAnd,
    OpenUiTokenKind.eqEq || OpenUiTokenKind.notEq => _precEq,
    OpenUiTokenKind.greater || OpenUiTokenKind.less || OpenUiTokenKind.greaterEq || OpenUiTokenKind.lessEq => _precCmp,
    OpenUiTokenKind.plus || OpenUiTokenKind.minus => _precAdd,
    OpenUiTokenKind.star || OpenUiTokenKind.slash || OpenUiTokenKind.percent => _precMul,
    OpenUiTokenKind.dot || OpenUiTokenKind.lBrack => _precMember,
    _ => 0,
  };

  late OpenUiAst Function([int minPrec]) parseExpr;

  OpenUiCompNode parseComp({bool isFn = false}) {
    final name = cur().value! as String;
    adv();
    eat(OpenUiTokenKind.lParen);
    final args = <OpenUiAst>[];
    while (cur().kind != OpenUiTokenKind.rParen && cur().kind != OpenUiTokenKind.eof) {
      args.add(parseExpr(0));
      if (cur().kind == OpenUiTokenKind.comma) adv();
    }
    eat(OpenUiTokenKind.rParen);
    return OpenUiCompNode(name: name, args: args, isFunctionCall: isFn);
  }

  OpenUiArrNode parseArr() {
    adv();
    final els = <OpenUiAst>[];
    while (cur().kind != OpenUiTokenKind.rBrack && cur().kind != OpenUiTokenKind.eof) {
      els.add(parseExpr(0));
      if (cur().kind == OpenUiTokenKind.comma) adv();
    }
    eat(OpenUiTokenKind.rBrack);
    return OpenUiArrNode(els);
  }

  OpenUiObjNode parseObj() {
    adv();
    final entries = <(String, OpenUiAst)>[];
    while (cur().kind != OpenUiTokenKind.rBrace && cur().kind != OpenUiTokenKind.eof) {
      final kt = cur();
      final key = switch (kt.kind) {
        OpenUiTokenKind.ident || OpenUiTokenKind.str || OpenUiTokenKind.typeName || OpenUiTokenKind.numLit => () {
          adv();
          return _tokenKeyString(kt);
        }(),
        OpenUiTokenKind.stateVar => () {
          adv();
          final raw = kt.value! as String;
          return raw.startsWith(r'$') ? raw.substring(1) : raw;
        }(),
        _ => () {
          adv();
          return '?';
        }(),
      };
      eat(OpenUiTokenKind.colon);
      entries.add((key, parseExpr(0)));
      if (cur().kind == OpenUiTokenKind.comma) adv();
    }
    eat(OpenUiTokenKind.rBrace);
    return OpenUiObjNode(entries);
  }

  OpenUiAst parsePrefix() {
    final tok = cur();
    switch (tok.kind) {
      case OpenUiTokenKind.str:
        adv();
        return OpenUiStrNode(tok.value! as String);
      case OpenUiTokenKind.numLit:
        adv();
        return OpenUiNumNode(tok.value! as num);
      case OpenUiTokenKind.trueKw:
        adv();
        return const OpenUiBoolNode(true);
      case OpenUiTokenKind.falseKw:
        adv();
        return const OpenUiBoolNode(false);
      case OpenUiTokenKind.nullKw:
        adv();
        return const OpenUiNullNode();
      case OpenUiTokenKind.lBrack:
        return parseArr();
      case OpenUiTokenKind.lBrace:
        return parseObj();
      case OpenUiTokenKind.stateVar:
        final name = tok.value! as String;
        adv();
        if (cur().kind == OpenUiTokenKind.equals) {
          adv();
          return OpenUiAssignNode(name, parseExpr(0));
        }
        return OpenUiStateRefNode(name);
      case OpenUiTokenKind.typeName:
        final name = tok.value! as String;
        final nextKind = pos + 1 < tokens.length ? tokens[pos + 1].kind : OpenUiTokenKind.eof;
        if (nextKind == OpenUiTokenKind.lParen && (!isOpenUiBuiltin(name) || name == 'Action')) {
          return parseComp();
        }
        adv();
        return OpenUiRefNode(name);
      case OpenUiTokenKind.builtinCall:
        final name = tok.value! as String;
        final nextKind = pos + 1 < tokens.length ? tokens[pos + 1].kind : OpenUiTokenKind.eof;
        if (nextKind == OpenUiTokenKind.lParen) {
          return parseComp(isFn: !isOpenUiBuiltin(name));
        }
        adv();
        return OpenUiRefNode(name);
      case OpenUiTokenKind.ident:
        adv();
        return OpenUiRefNode(tok.value! as String);
      case OpenUiTokenKind.notOp:
        adv();
        return OpenUiUnaryOpNode('!', parseExpr(_precUnary));
      case OpenUiTokenKind.minus:
        adv();
        return OpenUiUnaryOpNode('-', parseExpr(_precUnary));
      case OpenUiTokenKind.lParen:
        adv();
        final inner = parseExpr(0);
        eat(OpenUiTokenKind.rParen);
        return inner;
      default:
        adv();
        return const OpenUiNullNode();
    }
  }

  OpenUiAst parseInfix(OpenUiAst left) {
    final tok = cur();
    switch (tok.kind) {
      case OpenUiTokenKind.plus:
        adv();
        return OpenUiBinOpNode('+', left, parseExpr(_precAdd));
      case OpenUiTokenKind.minus:
        adv();
        return OpenUiBinOpNode('-', left, parseExpr(_precAdd));
      case OpenUiTokenKind.star:
        adv();
        return OpenUiBinOpNode('*', left, parseExpr(_precMul));
      case OpenUiTokenKind.slash:
        adv();
        return OpenUiBinOpNode('/', left, parseExpr(_precMul));
      case OpenUiTokenKind.percent:
        adv();
        return OpenUiBinOpNode('%', left, parseExpr(_precMul));
      case OpenUiTokenKind.eqEq:
        adv();
        return OpenUiBinOpNode('==', left, parseExpr(_precEq));
      case OpenUiTokenKind.notEq:
        adv();
        return OpenUiBinOpNode('!=', left, parseExpr(_precEq));
      case OpenUiTokenKind.greater:
        adv();
        return OpenUiBinOpNode('>', left, parseExpr(_precCmp));
      case OpenUiTokenKind.less:
        adv();
        return OpenUiBinOpNode('<', left, parseExpr(_precCmp));
      case OpenUiTokenKind.greaterEq:
        adv();
        return OpenUiBinOpNode('>=', left, parseExpr(_precCmp));
      case OpenUiTokenKind.lessEq:
        adv();
        return OpenUiBinOpNode('<=', left, parseExpr(_precCmp));
      case OpenUiTokenKind.andOp:
        adv();
        return OpenUiBinOpNode('&&', left, parseExpr(_precAnd));
      case OpenUiTokenKind.orOp:
        adv();
        return OpenUiBinOpNode('||', left, parseExpr(_precOr));
      case OpenUiTokenKind.question:
        adv();
        final thenBranch = parseExpr(0);
        eat(OpenUiTokenKind.colon);
        final elseBranch = parseExpr(0);
        return OpenUiTernaryNode(left, thenBranch, elseBranch);
      case OpenUiTokenKind.dot:
        adv();
        final ft = cur();
        final field = switch (ft.kind) {
          OpenUiTokenKind.ident || OpenUiTokenKind.typeName || OpenUiTokenKind.str || OpenUiTokenKind.numLit => () {
            adv();
            return _tokenKeyString(ft);
          }(),
          OpenUiTokenKind.stateVar => () {
            adv();
            final raw = ft.value! as String;
            return raw.startsWith(r'$') ? raw.substring(1) : raw;
          }(),
          _ => () {
            adv();
            return '?';
          }(),
        };
        return OpenUiMemberNode(left, field);
      case OpenUiTokenKind.lBrack:
        adv();
        final idx = parseExpr(0);
        eat(OpenUiTokenKind.rBrack);
        return OpenUiIndexNode(left, idx);
      default:
        return left;
    }
  }

  parseExpr = ([int minPrec = 0]) {
    var left = parsePrefix();
    while (infixPrec(cur()) > minPrec) {
      left = parseInfix(left);
    }
    return left;
  };

  return parseExpr(0);
}

// ─────────────────────────────────────────────────────────────────────────────
// JSON Schema 編譯器（支援官方 `library.json` 與自訂 LibrarySpec）
// ─────────────────────────────────────────────────────────────────────────────

final RegExp _recursiveSchemaNameRe = RegExp(r'^__schema\d+$');
final RegExp _bindingSigRe = RegExp(r'(\w+)\??:\s*\$binding<');

Object? _inlineDataRefs(Object? node, Map<String, Object?> dataDefs, [Set<String> inlining = const {}]) {
  if (node is! Map) {
    if (node is List) {
      var changed = false;
      final copy = <Object?>[];
      for (final item in node) {
        final next = _inlineDataRefs(item, dataDefs, inlining);
        if (!identical(next, item)) changed = true;
        copy.add(next);
      }
      return changed ? copy : node;
    }
    return node;
  }
  final map = node.cast<String, Object?>();
  final ref = map[r'$ref'];
  if (ref is String) {
    if (!dataDefs.containsKey(ref) || inlining.contains(ref)) return node;
    final body = _inlineDataRefs(dataDefs[ref], dataDefs, {...inlining, ref});
    if (body is Map) {
      final merged = Map<String, Object?>.of(body.cast<String, Object?>());
      for (final entry in map.entries) {
        if (entry.key != r'$ref') merged[entry.key] = entry.value;
      }
      return merged;
    }
    return node;
  }
  var changed = false;
  final copy = <String, Object?>{};
  for (final entry in map.entries) {
    final next = _inlineDataRefs(entry.value, dataDefs, inlining);
    if (!identical(next, entry.value)) changed = true;
    copy[entry.key] = next;
  }
  return changed ? copy : node;
}

List<OpenUiParamDef> _compileSchemaParams(
  Map<String, Object?> def,
  Map<String, Object?> dataDefs, {
  Set<String> bindableProps = const {},
}) {
  final properties = def['properties'] is Map
      ? (def['properties']! as Map).cast<String, Object?>()
      : const <String, Object?>{};
  final requiredList = def['required'] is List ? (def['required']! as List).cast<String>() : const <String>[];
  return [
    for (final key in properties.keys)
      () {
        final rawProp = properties[key];
        final inlined = dataDefs.isNotEmpty ? _inlineDataRefs(rawProp, dataDefs) : rawProp;
        final schemaMap = inlined is Map ? inlined.cast<String, Object?>() : null;
        final (hasDef, defVal) = getOpenUiSchemaDefault(schemaMap);
        return OpenUiParamDef(
          name: key,
          required: requiredList.contains(key),
          hasDefault: hasDef,
          defaultValue: defVal,
          schema: schemaMap,
          bindable: bindableProps.contains(key),
        );
      }(),
  ];
}

/// 由 OpenUI `LibrarySpec`（或其中的 `schema` JSON）編譯出 `OpenUiCompiledLibrary`。
OpenUiCompiledLibrary compileOpenUiLibrarySpec(Map<String, Object?> specOrSchema, {List<String>? rootNames}) {
  final hasOuterSchema = specOrSchema['schema'] is Map;
  final schema = hasOuterSchema ? (specOrSchema['schema']! as Map).cast<String, Object?>() : specOrSchema;
  final rootFromSpec = specOrSchema['root'] is String ? [specOrSchema['root']! as String] : const <String>[];
  final compMeta = specOrSchema['components'] is Map
      ? (specOrSchema['components']! as Map).cast<String, Object?>()
      : const <String, Object?>{};

  final propsRoot = schema['properties'] is Map ? (schema['properties']! as Map).cast<String, Object?>() : null;
  final componentNames = propsRoot?.keys.toSet();
  final defsMap = schema[r'$defs'] is Map
      ? (schema[r'$defs']! as Map).cast<String, Object?>()
      : const <String, Object?>{};
  final actionsMap = schema['actions'] is Map
      ? (schema['actions']! as Map).cast<String, Object?>()
      : const <String, Object?>{};
  final functionsMap = schema['functions'] is Map
      ? (schema['functions']! as Map).cast<String, Object?>()
      : const <String, Object?>{};

  final actionNames = <String>{'ActionExpression', 'OpenUrl', 'ToAssistant', ...actionsMap.keys};
  final dataDefs = <String, Object?>{};
  for (final entry in defsMap.entries) {
    if (_recursiveSchemaNameRe.hasMatch(entry.key)) continue;
    final isData = componentNames != null ? !componentNames.contains(entry.key) : actionNames.contains(entry.key);
    if (isData) dataDefs['#/\$defs/${entry.key}'] = entry.value;
  }

  final components = <String, OpenUiComponentDef>{};
  for (final entry in defsMap.entries) {
    final name = entry.key;
    if (componentNames != null ? !componentNames.contains(name) : dataDefs.containsKey('#/\$defs/$name')) {
      continue;
    }
    if (entry.value is! Map) continue;
    final bindable = <String>{};
    final meta = compMeta[name];
    if (meta is Map && meta['signature'] is String) {
      for (final m in _bindingSigRe.allMatches(meta['signature']! as String)) {
        bindable.add(m.group(1)!);
      }
    }
    components[name] = OpenUiComponentDef(
      name: name,
      params: _compileSchemaParams((entry.value! as Map).cast<String, Object?>(), dataDefs, bindableProps: bindable),
    );
  }

  final calls = Map<String, OpenUiCallDef>.of(openUiBuiltinCalls);
  for (final entry in functionsMap.entries) {
    if (entry.value is! Map) continue;
    final fnDef = (entry.value! as Map).cast<String, Object?>();
    final paramsObj = fnDef['params'] is Map
        ? (fnDef['params']! as Map).cast<String, Object?>()
        : const <String, Object?>{};
    calls[entry.key] = OpenUiCallDef(
      kind: OpenUiCallKind.function,
      params: _compileSchemaParams(paramsObj, dataDefs),
      paramsSchema: paramsObj,
      returnsSchema: fnDef['returns'] is Map ? (fnDef['returns']! as Map).cast<String, Object?>() : null,
    );
  }
  for (final entry in actionsMap.entries) {
    if (entry.value is! Map) continue;
    final actDef = (entry.value! as Map).cast<String, Object?>();
    final paramsObj = actDef['params'] is Map
        ? (actDef['params']! as Map).cast<String, Object?>()
        : const <String, Object?>{};
    calls[entry.key] = OpenUiCallDef(
      kind: OpenUiCallKind.action,
      params: _compileSchemaParams(paramsObj, dataDefs),
      paramsSchema: paramsObj,
    );
  }

  return OpenUiCompiledLibrary(components: components, calls: calls, rootNames: rootNames ?? rootFromSpec);
}

// ─────────────────────────────────────────────────────────────────────────────
// 單趟 Schema 具現化（Materialization，第 2、8 節）
// ─────────────────────────────────────────────────────────────────────────────

class _MaterializeCtx extends OpenUiSchemaValidationContext {
  _MaterializeCtx({
    required this.syms,
    required OpenUiCompiledLibrary super.library,
    required super.errors,
    required this.unres,
    required super.partial,
    required this.unreached,
    required this.limits,
    super.currentStatementId,
  });

  final Map<String, OpenUiAst> syms;
  final List<String> unres;
  final Set<String> visited = {};
  final Set<String> unreached;
  final Map<String, Object?> memo = {};
  final OpenUiLimits limits;
  int expandedCount = 0;
  String? exceededLimit;

  OpenUiCompiledLibrary get lib => library!;
}

bool _containsDynamicValue(Object? v) {
  if (v == null || v is String || v is num || v is bool) return false;
  if (v is OpenUiAst) return true;
  if (v is List) return v.any(_containsDynamicValue);
  if (v is OpenUiElement) {
    return v.hasDynamicProps || v.props.values.any(_containsDynamicValue);
  }
  if (v is Map) {
    if (v['steps'] is List) return true;
    return v.values.any(_containsDynamicValue);
  }
  return false;
}

OpenUiElement _withStatementId(OpenUiElement el, String id) {
  if (el.statementId == null || el.statementId == id) {
    el.statementId = id;
    return el;
  }
  return el.copyWith(statementId: id);
}

T _withStatement<T>(_MaterializeCtx ctx, String id, T Function() fn) {
  final prev = ctx.currentStatementId;
  ctx.currentStatementId = id;
  try {
    return fn();
  } finally {
    ctx.currentStatementId = prev;
  }
}

bool _isRuntimeCall(String name, _MaterializeCtx ctx) => ctx.lib.calls.containsKey(name) || isOpenUiReservedCall(name);

Object? _resolveRef(String name, _MaterializeCtx ctx, {required bool exprMode, required int depth}) {
  if (ctx.visited.contains(name) || !ctx.syms.containsKey(name)) {
    ctx.unres.add(name);
    return exprMode ? OpenUiPlaceholderNode(name) : null;
  }
  if (depth > ctx.limits.maxDepth) {
    ctx.exceededLimit ??= '卡片嵌套超过 ${ctx.limits.maxDepth} 层上限';
    return exprMode ? OpenUiPlaceholderNode(name) : null;
  }
  final target = ctx.syms[name]!;
  ctx.unreached.remove(name);
  if (target is OpenUiCompNode && isOpenUiReservedCall(target.name)) {
    final rk = target.name == 'Mutation' ? OpenUiRuntimeRefKind.mutation : OpenUiRuntimeRefKind.query;
    return OpenUiRuntimeRefNode(name, rk);
  }
  final key = '${exprMode ? 'expr' : 'val'}:$name';
  if (ctx.memo.containsKey(key)) {
    final cached = ctx.memo[key];
    // 統計重複引用展開的元件數，攔截菱形 DAG 指數膨脹。
    if (!exprMode && cached is OpenUiElement) {
      _countExpandedElements(cached, ctx);
      if (ctx.exceededLimit != null) return null;
    }
    return cached;
  }
  ctx.visited.add(name);
  try {
    return _withStatement(ctx, name, () {
      final unresBefore = ctx.unres.length;
      Object? value = exprMode
          ? _materializeExprInternal(target, ctx, const {}, depth + 1)
          : _materializeValue(target, ctx, depth + 1);
      if (!exprMode && value is OpenUiElement) {
        value = _withStatementId(value, name);
      }
      if (ctx.unres.length == unresBefore && ctx.exceededLimit == null) {
        ctx.memo[key] = value;
      }
      return value;
    });
  } finally {
    ctx.visited.remove(name);
  }
}

void _countExpandedElements(OpenUiElement el, _MaterializeCtx ctx) {
  ctx.expandedCount++;
  if (ctx.expandedCount > ctx.limits.maxExpandedNodes) {
    ctx.exceededLimit ??= '展开节点超过 ${ctx.limits.maxExpandedNodes} 个上限';
    return;
  }
  for (final v in el.props.values) {
    if (v is OpenUiElement) {
      _countExpandedElements(v, ctx);
    } else if (v is List) {
      for (final item in v) {
        if (item is OpenUiElement) _countExpandedElements(item, ctx);
        if (ctx.exceededLimit != null) return;
      }
    }
    if (ctx.exceededLimit != null) return;
  }
}

Map<String, OpenUiAst>? _mapCallArgs(String name, List<OpenUiAst> args, OpenUiCallDef def, _MaterializeCtx ctx) {
  final params = def.params;
  if (args.length > params.length) {
    pushOpenUiValidationError(
      ctx,
      code: 'excess-args',
      component: name,
      path: '',
      message:
          '$name takes ${params.length} arg(s), got ${args.length} (${args.length - params.length} excess dropped)',
    );
  }
  final mapped = mapOpenUiPositionalArgs(args, params);
  var invalid = false;
  final errorsBefore = ctx.errors.length;
  for (final p in params) {
    final arg = mapped[p.name];
    final (isLit, litVal) = arg != null ? tryExtractOpenUiLiteral(arg) : (true, null);
    if (!isLit) continue;
    if (arg == null || litVal == null) {
      if (!p.required || p.hasDefault) continue;
      if (arg != null && allowsOpenUiNull(p.schema)) continue;
      final sig = buildOpenUiParamsSignature(name, params);
      pushOpenUiValidationError(
        ctx,
        code: arg != null ? 'null-required' : 'missing-required',
        component: name,
        path: '/${p.name}',
        message: arg != null
            ? 'required field "/${p.name}" cannot be null — signature: $sig'
            : 'missing required field "/${p.name}" — signature: $sig',
      );
      invalid = true;
      continue;
    }
    var next = validateOpenUiSchemaValue(litVal, p.schema, name, '/${p.name}', ctx);
    if (identical(next, openUiInvalidValue)) {
      next = resolveOpenUiInvalidValue(required: p.required, hasDefault: p.hasDefault, defaultValue: p.defaultValue);
    }
    if (identical(next, openUiInvalidValue)) {
      invalid = true;
    } else if (isOpenUiOmittedProp(next)) {
      mapped.remove(p.name);
    } else if (!identical(next, litVal)) {
      mapped[p.name] = toOpenUiLiteralAst(next);
    }
  }
  if (def.kind == OpenUiCallKind.action && ctx.errors.length > errorsBefore) {
    invalid = true;
  }
  return invalid ? null : mapped;
}

OpenUiAst _materializeCall(OpenUiCompNode node, _MaterializeCtx ctx, OpenUiAst Function(OpenUiAst a) materializeArg) {
  final args = [for (final a in node.args) materializeArg(a)];
  final def = ctx.lib.calls[node.name];
  if (def == null || def.isLazy) return node.copyWith(args: args);
  final mappedProps = def.isBuiltin
      ? mapOpenUiPositionalArgs(args, def.params)
      : _mapCallArgs(node.name, args, def, ctx);
  if (mappedProps != null) return node.copyWith(args: args, mappedProps: mappedProps);
  return def.kind == OpenUiCallKind.action
      ? OpenUiCompNode(name: 'Action', args: const [OpenUiArrNode([])])
      : const OpenUiNullNode();
}

OpenUiAst? _materializeLazyBuiltin(OpenUiCompNode node, _MaterializeCtx ctx, Set<String> scopedRefs, int depth) {
  final def = ctx.lib.calls[node.name];
  if (def?.kind != OpenUiCallKind.function || !(def?.isLazy ?? false) || node.args.length < 3) {
    return null;
  }
  final varArg = node.args[1];
  final varName = switch (varArg) {
    OpenUiRefNode(:final name) => name,
    OpenUiStrNode(:final value) => value,
    _ => null,
  };
  if (varName == null) return null;
  final nextScoped = {...scopedRefs, varName};
  final recursed = [
    for (var i = 0; i < node.args.length; i++)
      i == 1 ? node.args[i] : _materializeExprInternal(node.args[i], ctx, nextScoped, depth + 1),
  ];
  return node.copyWith(args: recursed);
}

OpenUiAst _materializeExprInternal(OpenUiAst node, _MaterializeCtx ctx, Set<String> scopedRefs, [int depth = 0]) {
  if (depth > ctx.limits.maxDepth * 2) {
    ctx.exceededLimit ??= '表达式嵌套超过上限';
    return const OpenUiNullNode();
  }
  switch (node) {
    case OpenUiRefNode(:final name):
      return scopedRefs.contains(name) ? node : (_resolveRef(name, ctx, exprMode: true, depth: depth) as OpenUiAst);
    case OpenUiPlaceholderNode():
      return node;
    case OpenUiCompNode():
      if (node.isFunctionCall && !_isRuntimeCall(node.name, ctx)) {
        pushOpenUiValidationError(
          ctx,
          code: 'unknown-function',
          component: node.name,
          path: '',
          message: 'Unknown function "@${node.name}": not a built-in or action step. The call evaluates to null',
        );
        return const OpenUiNullNode();
      }
      final lazy = _materializeLazyBuiltin(node, ctx, scopedRefs, depth);
      if (lazy != null) return lazy;
      if (_isRuntimeCall(node.name, ctx)) {
        return _materializeCall(node, ctx, (a) => _materializeExprInternal(a, ctx, scopedRefs, depth + 1));
      }
      final recursedArgs = [for (final a in node.args) _materializeExprInternal(a, ctx, scopedRefs, depth + 1)];
      final compDef = ctx.lib.components[node.name];
      if (compDef != null) {
        return node.copyWith(args: recursedArgs, mappedProps: mapOpenUiPositionalArgs(recursedArgs, compDef.params));
      }
      pushOpenUiValidationError(
        ctx,
        code: 'unknown-component',
        component: node.name,
        path: '',
        message: 'Unknown component "${node.name}"',
      );
      return node.copyWith(args: recursedArgs);
    case OpenUiArrNode(:final elements):
      return OpenUiArrNode([for (final e in elements) _materializeExprInternal(e, ctx, scopedRefs, depth + 1)]);
    case OpenUiObjNode(:final entries):
      return OpenUiObjNode([
        for (final (k, v) in entries) (k, _materializeExprInternal(v, ctx, scopedRefs, depth + 1)),
      ]);
    case OpenUiBinOpNode(:final op, :final left, :final right):
      return OpenUiBinOpNode(
        op,
        _materializeExprInternal(left, ctx, scopedRefs, depth + 1),
        _materializeExprInternal(right, ctx, scopedRefs, depth + 1),
      );
    case OpenUiUnaryOpNode(:final op, :final operand):
      return OpenUiUnaryOpNode(op, _materializeExprInternal(operand, ctx, scopedRefs, depth + 1));
    case OpenUiTernaryNode(:final cond, :final thenBranch, :final elseBranch):
      return OpenUiTernaryNode(
        _materializeExprInternal(cond, ctx, scopedRefs, depth + 1),
        _materializeExprInternal(thenBranch, ctx, scopedRefs, depth + 1),
        _materializeExprInternal(elseBranch, ctx, scopedRefs, depth + 1),
      );
    case OpenUiMemberNode(:final object, :final field):
      return OpenUiMemberNode(_materializeExprInternal(object, ctx, scopedRefs, depth + 1), field);
    case OpenUiIndexNode(:final object, :final index):
      return OpenUiIndexNode(
        _materializeExprInternal(object, ctx, scopedRefs, depth + 1),
        _materializeExprInternal(index, ctx, scopedRefs, depth + 1),
      );
    case OpenUiAssignNode(:final target, :final value):
      return OpenUiAssignNode(target, _materializeExprInternal(value, ctx, scopedRefs, depth + 1));
    default:
      return node;
  }
}

Object? _materializeValue(OpenUiAst node, _MaterializeCtx ctx, [int depth = 0]) {
  if (ctx.exceededLimit != null) return null;
  if (depth > ctx.limits.maxDepth) {
    ctx.exceededLimit = '卡片嵌套超过 ${ctx.limits.maxDepth} 层上限';
    return null;
  }

  switch (node) {
    case OpenUiRefNode(:final name):
      return _resolveRef(name, ctx, exprMode: false, depth: depth);
    case OpenUiStrNode(:final value):
      return value;
    case OpenUiNumNode(:final value):
      return normalizeOpenUiNum(value);
    case OpenUiBoolNode(:final value):
      return value;
    case OpenUiNullNode() || OpenUiPlaceholderNode():
      return null;
    case OpenUiArrNode(:final elements):
      if (elements.length > ctx.limits.maxChartPoints && elements.length > ctx.limits.maxChildrenPerNode) {
        ctx.exceededLimit = '单层列表项超过上限（${elements.length}）';
        return const <Object?>[];
      }
      final items = <Object?>[];
      for (final e in elements) {
        if (e is OpenUiPlaceholderNode) continue;
        final val = _materializeValue(e, ctx, depth);
        if (val == null && (e is OpenUiCompNode || e is OpenUiRefNode)) continue;
        items.add(val);
      }
      return items;
    case OpenUiObjNode(:final entries):
      return <String, Object?>{for (final (k, v) in entries) k: _materializeValue(v, ctx, depth)};
    case OpenUiCompNode():
      final name = node.name;
      final args = node.args;
      if (node.isFunctionCall && !_isRuntimeCall(name, ctx)) {
        pushOpenUiValidationError(
          ctx,
          code: 'unknown-function',
          component: name,
          path: '',
          message: 'Unknown function "@$name": not a built-in or action step. The call evaluates to null',
        );
        return null;
      }
      if (isOpenUiReservedCall(name)) {
        pushOpenUiValidationError(
          ctx,
          code: 'inline-reserved',
          component: name,
          path: '',
          message: '$name() must be declared as a top-level statement, not used inline as a value',
        );
        return null;
      }
      if (_isRuntimeCall(name, ctx)) {
        final lazy = _materializeLazyBuiltin(node, ctx, const {}, depth);
        if (lazy != null) return lazy;
        return _materializeCall(node, ctx, (a) => _materializeExprInternal(a, ctx, const {}, depth + 1));
      }

      final def = ctx.lib.components[name];
      if (def == null) {
        pushOpenUiValidationError(
          ctx,
          code: 'unknown-component',
          component: name,
          path: '',
          message: 'Unknown component "$name"',
        );
        return null;
      }

      ctx.expandedCount++;
      if (ctx.expandedCount > ctx.limits.maxExpandedNodes) {
        ctx.exceededLimit = '展开节点超过 ${ctx.limits.maxExpandedNodes} 个上限';
        return null;
      }

      final props = <String, Object?>{};
      var dropComponent = false;
      var pendingChildCount = 0;
      final count = math.min(def.params.length, args.length);
      for (var i = 0; i < count; i++) {
        final param = def.params[i];
        final argAst = args[i];
        if (param.name == 'children' && argAst is OpenUiArrNode) {
          for (final item in argAst.elements) {
            if ((item is OpenUiRefNode && !ctx.syms.containsKey(item.name)) || item is OpenUiPlaceholderNode) {
              pendingChildCount++;
            }
          }
        }
        final val = _materializeValue(argAst, ctx, depth + 1);
        props[param.name] = val;
        if (param.schema == null) continue;
        var next = validateOpenUiSchemaValue(val, param.schema, name, '/${param.name}', ctx);
        if (identical(next, openUiInvalidValue)) {
          next = resolveOpenUiInvalidValue(
            required: param.required,
            hasDefault: param.hasDefault,
            defaultValue: param.defaultValue,
          );
          if (identical(next, openUiInvalidValue)) {
            dropComponent = true;
          } else if (isOpenUiOmittedProp(next)) {
            props.remove(param.name);
          }
        }
        if (!identical(next, openUiInvalidValue) && !isOpenUiOmittedProp(next)) {
          props[param.name] = next;
        }
      }

      if (args.length > def.params.length) {
        pushOpenUiValidationError(
          ctx,
          code: 'excess-args',
          component: name,
          path: '',
          message:
              '$name takes ${def.params.length} arg(s), got ${args.length} (${args.length - def.params.length} excess dropped)',
        );
      }

      final missingRequired = [
        for (final p in def.params)
          if (p.required && (!props.containsKey(p.name) || (props[p.name] == null && !allowsOpenUiNull(p.schema)))) p,
      ];
      if (missingRequired.isNotEmpty) {
        final stillInvalid = <OpenUiParamDef>[];
        for (final p in missingRequired) {
          if (p.hasDefault) {
            props[p.name] = p.defaultValue;
          } else {
            stillInvalid.add(p);
          }
        }
        if (stillInvalid.isNotEmpty) {
          final sig = buildOpenUiParamsSignature(name, def.params);
          for (final p in stillInvalid) {
            final isNull = props.containsKey(p.name);
            pushOpenUiValidationError(
              ctx,
              code: isNull ? 'null-required' : 'missing-required',
              component: name,
              path: '/${p.name}',
              message: isNull
                  ? 'required field "/${p.name}" cannot be null — signature: $sig'
                  : 'missing required field "/${p.name}" — signature: $sig',
            );
          }
          return null;
        }
      }

      if (dropComponent) return null;

      final hasDynamic = props.values.any(_containsDynamicValue);
      return OpenUiElement(
        typeName: name,
        props: props,
        partial: ctx.partial,
        hasDynamicProps: hasDynamic,
        componentId: node.componentId,
        pendingChildren: pendingChildCount,
      );

    default:
      if (isOpenUiRuntimeExpr(node)) {
        return _materializeExprInternal(node, ctx, const {}, depth);
      }
      return node;
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 入口選擇、狀態預設值計算與解析結果組裝
// ─────────────────────────────────────────────────────────────────────────────

OpenUiStatement _classifyStatement(OpenUiRawStmt raw, OpenUiAst expr) {
  if (expr is OpenUiCompNode && expr.name == 'Query') {
    return OpenUiStatement(kind: OpenUiStmtKind.query, id: raw.id, expr: expr, callArgs: expr.args);
  }
  if (expr is OpenUiCompNode && expr.name == 'Mutation') {
    return OpenUiStatement(kind: OpenUiStmtKind.mutation, id: raw.id, expr: expr, callArgs: expr.args);
  }
  if (raw.idKind == OpenUiTokenKind.stateVar) {
    return OpenUiStatement(kind: OpenUiStmtKind.state, id: raw.id, expr: expr);
  }
  return OpenUiStatement(kind: OpenUiStmtKind.value, id: raw.id, expr: expr);
}

bool _isComponentCall(OpenUiAst? node) =>
    node is OpenUiCompNode && !node.isFunctionCall && !isOpenUiBuiltin(node.name) && !isOpenUiReservedCall(node.name);

({String id, bool fallback, String matchedRoot})? _pickEntry(
  Map<String, OpenUiStatement> stmtMap,
  List<String> rootNames,
) {
  if (stmtMap.containsKey('root')) {
    return (id: 'root', fallback: false, matchedRoot: rootNames.isNotEmpty ? rootNames.first : '');
  }
  if (rootNames.isEmpty) return null;
  // 依 rootNames 優先序（或第一個匹配的 value 陳述式）尋找備援入口。
  for (final stmt in stmtMap.values) {
    if (stmt.kind == OpenUiStmtKind.value &&
        _isComponentCall(stmt.expr) &&
        rootNames.contains((stmt.expr as OpenUiCompNode).name)) {
      return (id: stmt.id, fallback: true, matchedRoot: (stmt.expr as OpenUiCompNode).name);
    }
  }
  return null;
}

bool _resolvesToComponentCall(OpenUiAst? node, Map<String, OpenUiAst> syms) {
  final seen = <String>{};
  var cur = node;
  while (cur is OpenUiRefNode && !seen.contains(cur.name)) {
    seen.add(cur.name);
    cur = syms[cur.name];
  }
  return _isComponentCall(cur);
}

bool _containsComponent(OpenUiAst node) {
  var found = false;
  walkOpenUiAst(node, (cur) {
    if (_isComponentCall(cur)) found = true;
  });
  return found;
}

List<String> _collectStateDeps(Object? node) {
  if (node is! OpenUiAst) return const [];
  final refs = <String>{};
  walkOpenUiAst(node, (cur) {
    if (cur is OpenUiStateRefNode) refs.add(cur.name);
  });
  return refs.toList();
}

List<String> _collectQueryReads(List<OpenUiAst?> nodes) {
  final reads = <String>{};
  for (final node in nodes) {
    if (node == null) continue;
    walkOpenUiAst(node, (cur) {
      if (cur is OpenUiRuntimeRefNode && cur.refKind == OpenUiRuntimeRefKind.query) {
        reads.add(cur.name);
      }
    });
  }
  return reads.toList();
}

List<List<String>> _findQueryCycles(List<OpenUiQueryStatement> queries) {
  final order = <String, int>{for (var i = 0; i < queries.length; i++) queries[i].statementId: i};
  final reads = <String, List<String>>{for (final q in queries) q.statementId: q.waitFor};
  final done = <String>{};
  final path = <String>[];
  final cycles = <List<String>>[];

  void visit(String id) {
    path.add(id);
    for (final dep in reads[id] ?? const <String>[]) {
      final at = path.indexOf(dep);
      if (at >= 0) {
        final loop = path.sublist(at)..sort((a, b) => order[a]!.compareTo(order[b]!));
        cycles.add(loop);
      } else if (reads.containsKey(dep) && !done.contains(dep)) {
        visit(dep);
      }
    }
    path.removeLast();
    done.add(id);
  }

  for (final q in queries) {
    if (!done.contains(q.statementId)) visit(q.statementId);
  }
  return cycles;
}

bool _onlyBuiltinFunctions(OpenUiAst node) {
  var ok = true;
  walkOpenUiAst(node, (cur) {
    if (cur is OpenUiCompNode && openUiBuiltinCalls[cur.name]?.kind != OpenUiCallKind.function) {
      ok = false;
    }
  });
  return ok;
}

Object? _evalStateDefault(Object? value, Map<String, Object?> declared, OpenUiLimits limits) {
  if (value is OpenUiAst) {
    if (!_onlyBuiltinFunctions(value)) return null;
    final env = OpenUiEvalEnv(getState: (name) => declared[name], resolveRef: (_) => null, limits: limits);
    return evaluateOpenUiAst(value, env);
  }
  if (value is List) {
    return [for (final item in value) _evalStateDefault(item, declared, limits)];
  }
  if (value is Map && value is! OpenUiElement) {
    return <String, Object?>{
      for (final entry in value.entries) '${entry.key}': _evalStateDefault(entry.value, declared, limits),
    };
  }
  return value;
}

class _PartialTailRef {
  const _PartialTailRef(this.name, this.stmts);
  final String name;
  final Set<OpenUiStatement> stmts;
}

OpenUiParseResult _buildParseResult({
  required Map<String, OpenUiStatement> stmtMap,
  required List<OpenUiStatement> typedStmts,
  required bool wasIncomplete,
  required int stmtCount,
  required OpenUiCompiledLibrary library,
  required OpenUiLimits limits,
  _PartialTailRef? partialRef,
}) {
  if (stmtMap.length > limits.maxStatements) {
    return OpenUiParseResult.empty(incomplete: wasIncomplete, exceededLimit: '卡片语句数超过 ${limits.maxStatements} 条上限');
  }

  final entry = _pickEntry(stmtMap, library.rootNames);
  final syms = <String, OpenUiAst>{};
  for (final e in stmtMap.entries) {
    final expr = e.value.expr;
    syms[e.key] = expr;
    if (expr is OpenUiCompNode && expr.componentId == null || expr is! OpenUiCompNode) {
      var n = 0;
      walkOpenUiAst(expr, (node) {
        if (_isComponentCall(node)) {
          final comp = node as OpenUiCompNode;
          comp.componentId ??= identical(comp, expr) ? e.key : '${e.key}.${n++}';
        }
      });
    }
  }

  final unres = <String>[];
  final errors = <OpenUiError>[];
  final unreached = <String>{};
  for (final e in stmtMap.entries) {
    if (e.key == entry?.id) continue;
    if (e.value.kind != OpenUiStmtKind.value) continue;
    unreached.add(e.key);
  }

  final ctx = _MaterializeCtx(
    syms: syms,
    library: library,
    errors: errors,
    unres: unres,
    partial: wasIncomplete,
    unreached: unreached,
    limits: limits,
    currentStatementId: entry?.id,
  );

  OpenUiElement? root;
  OpenUiAst? rootExpression;
  if (entry != null) {
    final materialized = _materializeValue(syms[entry.id]!, ctx);
    if (materialized is OpenUiElement) {
      root = _withStatementId(materialized, entry.id);
    } else if (materialized is OpenUiAst && _containsComponent(materialized)) {
      rootExpression = materialized;
    }
  }

  final stateDeclarations = <String, Object?>{};
  final queryStatements = <OpenUiQueryStatement>[];
  final mutationStatements = <OpenUiMutationStatement>[];

  for (final stmt in typedStmts) {
    switch (stmt.kind) {
      case OpenUiStmtKind.state:
        stateDeclarations[stmt.id] = _evalStateDefault(_materializeValue(stmt.expr, ctx), stateDeclarations, limits);
      case OpenUiStmtKind.query:
        final args = _withStatement(
          ctx,
          stmt.id,
          () => [for (final a in stmt.callArgs) _materializeExprInternal(a, ctx, const {})],
        );
        final deps = args.length > 1 ? _collectStateDeps(args[1]) : const <String>[];
        final waitFor = _collectQueryReads([if (args.isNotEmpty) args[0], if (args.length > 1) args[1]]);
        queryStatements.add(
          OpenUiQueryStatement(
            statementId: stmt.id,
            toolAst: args.isNotEmpty ? args[0] : null,
            argsAst: args.length > 1 ? args[1] : null,
            defaultsAst: args.length > 2 ? args[2] : null,
            refreshAst: args.length > 3 ? args[3] : null,
            deps: deps,
            waitFor: waitFor,
          ),
        );
      case OpenUiStmtKind.mutation:
        final args = _withStatement(
          ctx,
          stmt.id,
          () => [for (final a in stmt.callArgs) _materializeExprInternal(a, ctx, const {})],
        );
        mutationStatements.add(
          OpenUiMutationStatement(
            statementId: stmt.id,
            toolAst: args.isNotEmpty ? args[0] : null,
            argsAst: args.length > 1 ? args[1] : null,
          ),
        );
      case OpenUiStmtKind.value:
        break;
    }
  }

  for (final cycle in _findQueryCycles(queryStatements)) {
    _withStatement(ctx, cycle.first, () {
      pushOpenUiValidationError(
        ctx,
        code: 'query-cycle',
        component: 'Query',
        path: '',
        message:
            'Queries ${cycle.join(', ')} read each other\'s results, so none of them can run first. They do not run',
      );
    });
  }

  for (final stmt in typedStmts) {
    final nodes = switch (stmt.kind) {
      OpenUiStmtKind.state || OpenUiStmtKind.value => [stmt.expr],
      OpenUiStmtKind.query || OpenUiStmtKind.mutation => stmt.callArgs,
    };
    for (final node in nodes) {
      for (final dep in _collectStateDeps(node)) {
        if (partialRef != null && dep == partialRef.name && partialRef.stmts.contains(stmt)) {
          continue;
        }
        stateDeclarations.putIfAbsent(dep, () => null);
      }
    }
  }

  ctx.currentStatementId = entry?.id;
  final rootCompLabel = entry != null && entry.matchedRoot.isNotEmpty
      ? entry.matchedRoot
      : (library.rootNames.isNotEmpty ? library.rootNames.first : '');
  if (entry == null) {
    pushOpenUiValidationError(
      ctx,
      code: 'no-root',
      component: rootCompLabel,
      path: '',
      message: rootCompLabel.isNotEmpty
          ? 'No root statement, and no statement calls the root component $rootCompLabel'
          : 'No root statement',
    );
  } else if (root == null && rootExpression == null && !_resolvesToComponentCall(syms[entry.id], syms)) {
    pushOpenUiValidationError(
      ctx,
      code: 'no-root',
      component: rootCompLabel,
      path: '',
      message: 'root does not evaluate to a component',
    );
  } else if (entry.fallback) {
    pushOpenUiValidationError(
      ctx,
      code: 'no-root',
      component: rootCompLabel,
      path: '',
      severity: root != null ? 'warning' : null,
      message: root != null
          ? 'No root statement. Rendering the first statement that calls the root component $rootCompLabel'
          : 'No root statement',
    );
  }

  final orphaned = entry != null ? unreached.toList() : const <String>[];

  return OpenUiParseResult(
    root: ctx.exceededLimit == null ? root : null,
    rootExpression: ctx.exceededLimit == null ? rootExpression : null,
    incomplete: wasIncomplete,
    unresolved: unres,
    orphaned: orphaned,
    statementCount: stmtCount,
    errors: errors,
    stateDeclarations: stateDeclarations,
    queryStatements: queryStatements,
    mutationStatements: mutationStatements,
    exceededLimit: ctx.exceededLimit,
  );
}

// ─────────────────────────────────────────────────────────────────────────────
// 公開 API：單趟批次解析、串流增量解析、增量編輯合併與反向序列化
// ─────────────────────────────────────────────────────────────────────────────

/// 批次解析完整或部分 OpenUI Lang 源碼。
OpenUiParseResult parseOpenUi(
  String input,
  OpenUiCompiledLibrary library, {
  bool extractFences = true,
  OpenUiLimits limits = OpenUiLimits.strict,
}) {
  if (utf8.encode(input).length > limits.maxSourceBytes) {
    return OpenUiParseResult.empty(incomplete: false, exceededLimit: '卡片内容超过 ${limits.maxSourceBytes ~/ 1024} KB 上限');
  }
  final trimmed = preprocessOpenUiSource(input, extractFences: extractFences);
  if (trimmed.isEmpty) return OpenUiParseResult.empty();

  final closed = autoCloseOpenUi(trimmed);
  final stmts = splitOpenUiStatements(tokenizeOpenUi(closed.text));
  if (stmts.isEmpty) return OpenUiParseResult.empty(incomplete: closed.wasIncomplete);

  final stmtMap = <String, OpenUiStatement>{};
  for (final s in stmts) {
    final expr = parseOpenUiExpression(s.tokens);
    stmtMap[s.id] = _classifyStatement(s, expr);
  }

  return _buildParseResult(
    stmtMap: stmtMap,
    typedStmts: stmtMap.values.toList(),
    wasIncomplete: closed.wasIncomplete,
    stmtCount: stmtMap.length,
    library: library,
    limits: limits,
  );
}

final RegExp _tailDollarRe = RegExp(r'\$\w+$');

/// 串流增量解析器：已完成陳述式只解析一次，僅在尾段做隱式閉合，且當 `complete == true` 時與批次解析完全一致。
class OpenUiStreamingParser {
  OpenUiStreamingParser(this.library, {this.extractFences = true, this.limits = OpenUiLimits.strict});

  final OpenUiCompiledLibrary library;
  final bool extractFences;
  final OpenUiLimits limits;

  String _buf = '';
  String _cleaned = '';
  int _completedEnd = 0;
  final Map<String, OpenUiStatement> _completedStmtMap = {};
  int _completedCount = 0;

  void reset() {
    _buf = '';
    _cleaned = '';
    _completedEnd = 0;
    _completedStmtMap.clear();
    _completedCount = 0;
  }

  OpenUiParseResult push(String chunk, {bool complete = false}) {
    _buf += chunk;
    return getResult(complete: complete);
  }

  OpenUiParseResult setText(String fullText, {bool complete = false}) {
    if (fullText.length < _buf.length || !fullText.startsWith(_buf)) {
      reset();
    }
    final delta = fullText.substring(_buf.length);
    if (delta.isNotEmpty) _buf += delta;
    return getResult(complete: complete);
  }

  void _addStmt(String text) {
    final t = text.trim();
    if (t.isEmpty) return;
    for (final s in splitOpenUiStatements(tokenizeOpenUi(t))) {
      final expr = parseOpenUiExpression(s.tokens);
      _completedStmtMap[s.id] = _classifyStatement(s, expr);
      _completedCount++;
    }
  }

  void _refreshCleaned() {
    final next = preprocessOpenUiSource(_buf, extractFences: extractFences);
    if (_completedEnd > 0 && !next.startsWith(_cleaned.substring(0, _completedEnd))) {
      _completedEnd = 0;
      _completedStmtMap.clear();
      _completedCount = 0;
    }
    _cleaned = next;
  }

  int _scanNewCompleted() {
    var depth = 0;
    var ternaryDepth = 0;
    int? inStr;
    var esc = false;
    var stmtStart = _completedEnd;

    for (var i = _completedEnd; i < _cleaned.length; i++) {
      final c = _cleaned.codeUnitAt(i);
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
      if (c == 0x28 || c == 0x5B || c == 0x7B) {
        depth++;
      } else if (c == 0x29 || c == 0x5D || c == 0x7D) {
        if (depth > 0) depth--;
      } else if (c == 0x3F /* ? */ && depth == 0) {
        ternaryDepth++;
      } else if (c == 0x3A /* : */ && depth == 0 && ternaryDepth > 0) {
        ternaryDepth--;
      } else if (c == 0x0A /* \n */ && depth <= 0 && ternaryDepth <= 0) {
        var peek = i + 1;
        while (peek < _cleaned.length) {
          final pc = _cleaned.codeUnitAt(peek);
          if (pc == 0x20 || pc == 0x09 || pc == 0x0D || pc == 0x0A) {
            peek++;
          } else {
            break;
          }
        }
        if (peek < _cleaned.length) {
          final pc = _cleaned.codeUnitAt(peek);
          if (pc == 0x3F || (pc == 0x3A && ternaryDepth > 0)) {
            continue;
          }
        }
        final t = _cleaned.substring(stmtStart, i).trim();
        if (t.isNotEmpty) _addStmt(t);
        stmtStart = i + 1;
        _completedEnd = i + 1;
      }
    }
    return stmtStart;
  }

  OpenUiParseResult getResult({bool complete = false}) {
    if (utf8.encode(_buf).length > limits.maxSourceBytes) {
      return OpenUiParseResult.empty(
        incomplete: !complete,
        exceededLimit: '卡片内容超过 ${limits.maxSourceBytes ~/ 1024} KB 上限',
      );
    }
    _refreshCleaned();
    final pendingStart = _scanNewCompleted();
    final pendingText = _cleaned.substring(pendingStart).trim();

    if (pendingText.isEmpty) {
      if (_completedCount == 0) return OpenUiParseResult.empty();
      return _buildParseResult(
        stmtMap: _completedStmtMap,
        typedStmts: _completedStmtMap.values.toList(),
        wasIncomplete: false,
        stmtCount: _completedCount,
        library: library,
        limits: limits,
      );
    }

    final closed = autoCloseOpenUi(pendingText);
    final stmts = splitOpenUiStatements(tokenizeOpenUi(closed.text));
    if (stmts.isEmpty) {
      if (_completedCount == 0) return OpenUiParseResult.empty(incomplete: closed.wasIncomplete);
      return _buildParseResult(
        stmtMap: _completedStmtMap,
        typedStmts: _completedStmtMap.values.toList(),
        wasIncomplete: closed.wasIncomplete,
        stmtCount: _completedCount,
        library: library,
        limits: limits,
      );
    }

    final allStmtMap = Map<String, OpenUiStatement>.of(_completedStmtMap);
    final pendingStmts = <OpenUiStatement>{};
    for (final s in stmts) {
      if (!complete && _completedStmtMap.containsKey(s.id) && closed.wasIncomplete) continue;
      final expr = parseOpenUiExpression(s.tokens);
      final stmt = _classifyStatement(s, expr);
      allStmtMap[s.id] = stmt;
      pendingStmts.add(stmt);
    }

    String? tailName;
    if (!complete) {
      final m = _tailDollarRe.firstMatch(_buf);
      final tail = m?.group(0);
      if (tail != null && pendingText.endsWith(tail)) {
        final prefix = pendingText.substring(0, pendingText.length - tail.length);
        final fullAppearance = RegExp('${RegExp.escape(tail)}(?!\\w)');
        if (!fullAppearance.hasMatch(prefix)) {
          tailName = tail;
        }
      }
    }

    return _buildParseResult(
      stmtMap: allStmtMap,
      typedStmts: allStmtMap.values.toList(),
      wasIncomplete: closed.wasIncomplete,
      stmtCount: _completedCount + stmts.length,
      library: library,
      limits: limits,
      partialRef: tailName != null ? _PartialTailRef(tailName, pendingStmts) : null,
    );
  }
}

/// 增量編輯合併（第 7 節）：依名稱覆蓋／新增、`name = null` 刪除，並清除自 `root` 與 `$state` 不可達的陳述式。
String mergeOpenUiStatements(String existing, String patch, {String rootId = 'root'}) {
  List<({String id, OpenUiAst ast, String raw})> parseRawStmts(String src) {
    final out = <({String id, OpenUiAst ast, String raw})>[];
    for (final s in splitOpenUiStatements(tokenizeOpenUi(src))) {
      final start = s.start ?? 0;
      final end = s.end ?? src.length;
      out.add((id: s.id, ast: parseOpenUiExpression(s.tokens), raw: src.substring(start, end).trimRight()));
    }
    return out;
  }

  final existingStmts = parseRawStmts(existing);
  final patchStmts = parseRawStmts(stripOpenUiFences(patch));
  if (existingStmts.isEmpty) {
    return [for (final s in patchStmts) s.raw].join('\n');
  }
  if (patchStmts.isEmpty) return existing;

  final merged = <String, String>{};
  final asts = <String, OpenUiAst>{};
  final order = <String>[];

  for (final stmt in existingStmts) {
    if (!merged.containsKey(stmt.id)) order.add(stmt.id);
    merged[stmt.id] = stmt.raw;
    asts[stmt.id] = stmt.ast;
  }
  for (final stmt in patchStmts) {
    if (stmt.ast is OpenUiNullNode) {
      merged.remove(stmt.id);
      asts.remove(stmt.id);
      order.remove(stmt.id);
      continue;
    }
    if (!merged.containsKey(stmt.id)) order.add(stmt.id);
    merged[stmt.id] = stmt.raw;
    asts[stmt.id] = stmt.ast;
  }

  if (asts.containsKey(rootId)) {
    final queue = <String>[
      rootId,
      for (final id in order)
        if (id.startsWith(r'$')) id,
    ];
    final reachable = queue.toSet();
    while (queue.isNotEmpty) {
      final id = queue.removeLast();
      final ast = asts[id];
      if (ast == null) continue;
      final refs = <String>{};
      walkOpenUiAst(ast, (cur) {
        if (cur is OpenUiRefNode) refs.add(cur.name);
        if (cur is OpenUiRuntimeRefNode) refs.add(cur.name);
      });
      for (final ref in refs) {
        if (!reachable.contains(ref) && asts.containsKey(ref)) {
          reachable.add(ref);
          queue.add(ref);
        }
      }
    }
    for (var i = order.length - 1; i >= 0; i--) {
      if (!reachable.contains(order[i])) {
        merged.remove(order[i]);
        order.removeAt(i);
      }
    }
  }

  return [
    for (final id in order)
      if (merged.containsKey(id)) merged[id]!,
  ].join('\n');
}

// ─────────────────────────────────────────────────────────────────────────────
// 元件樹反向序列化為 OpenUI Lang（第 9.2 節，`grammar/010-roundtrip-tree`）
// ─────────────────────────────────────────────────────────────────────────────

const Map<String, int> _opPrec = {
  '||': 2,
  '&&': 3,
  '==': 4,
  '!=': 4,
  '>': 5,
  '<': 5,
  '>=': 5,
  '<=': 5,
  '+': 6,
  '-': 6,
  '*': 7,
  '/': 7,
  '%': 7,
};

final RegExp _validUnquotedKeyRe = RegExp(r'^[A-Za-z_$][\w$]*$');

String serializeOpenUiAstNode(OpenUiAst node, Map<String, OpenUiCallDef> calls) {
  String operand(OpenUiAst child, int minPrec) {
    final inner = serializeOpenUiAstNode(child, calls);
    final prec = switch (child) {
      OpenUiTernaryNode() => 1,
      OpenUiBinOpNode(:final op) => _opPrec[op] ?? 0,
      OpenUiUnaryOpNode() => 8,
      _ => 10,
    };
    return prec < minPrec ? '($inner)' : inner;
  }

  return switch (node) {
    OpenUiStrNode(:final value) => jsonEncode(value),
    OpenUiNumNode(:final value) => openUiNumToString(value),
    OpenUiBoolNode(:final value) => value ? 'true' : 'false',
    OpenUiNullNode() => 'null',
    OpenUiPlaceholderNode(:final name) ||
    OpenUiStateRefNode(:final name) ||
    OpenUiRuntimeRefNode(:final name) ||
    OpenUiRefNode(:final name) => name,
    OpenUiArrNode(:final elements) => '[${[for (final e in elements) serializeOpenUiAstNode(e, calls)].join(', ')}]',
    OpenUiObjNode(:final entries) =>
      '{${[for (final (k, v) in entries) '${_validUnquotedKeyRe.hasMatch(k) ? k : jsonEncode(k)}: ${serializeOpenUiAstNode(v, calls)}'].join(', ')}}',
    OpenUiBinOpNode(:final op, :final left, :final right) => () {
      final p = _opPrec[op] ?? 0;
      return '${operand(left, p)} $op ${operand(right, p + 1)}';
    }(),
    OpenUiUnaryOpNode(:final op, operand: final child) => '$op${operand(child, 8)}',
    OpenUiTernaryNode(:final cond, :final thenBranch, :final elseBranch) =>
      '${operand(cond, 2)} ? ${operand(thenBranch, 2)} : ${operand(elseBranch, 2)}',
    OpenUiMemberNode(:final object, :final field) => '${operand(object, 9)}.$field',
    OpenUiIndexNode(:final object, :final index) => '${operand(object, 9)}[${serializeOpenUiAstNode(index, calls)}]',
    OpenUiAssignNode(:final target, :final value) => '$target = ${serializeOpenUiAstNode(value, calls)}',
    OpenUiCompNode(:final name, :final args) => () {
      final argStr = [for (final a in args) serializeOpenUiAstNode(a, calls)].join(', ');
      if (calls.containsKey(name) && name != 'Action') return '@$name($argStr)';
      return '$name($argStr)';
    }(),
  };
}

/// 將 `OpenUiElement` 樹反向序列化為 OpenUI Lang 源碼。
String serializeOpenUiTree(
  OpenUiElement root,
  OpenUiCompiledLibrary library, {
  Map<String, Object?>? stateDeclarations,
}) {
  final statements = <({String id, String text})>[];
  final registered = <String>{};

  late String Function(OpenUiElement node) serializeElementExpr;

  String serializeValue(Object? value) {
    if (value == null) return 'null';
    if (value is String) return jsonEncode(value);
    if (value is num) return openUiNumToString(value);
    if (value is bool) return value ? 'true' : 'false';
    if (value is OpenUiElement) {
      final sid = value.statementId;
      if (sid != null && sid.isNotEmpty) {
        if (!registered.contains(sid)) {
          final expr = serializeElementExpr(value);
          registered.add(sid);
          statements.add((id: sid, text: '$sid = $expr'));
        }
        return sid;
      }
      return serializeElementExpr(value);
    }
    if (value is OpenUiAst) {
      return serializeOpenUiAstNode(value, library.calls);
    }
    if (value is List) {
      return '[${[for (final el in value) serializeValue(el)].join(', ')}]';
    }
    if (value is Map) {
      return '{${[for (final e in value.entries) '${e.key}: ${serializeValue(e.value)}'].join(', ')}}';
    }
    return 'null';
  }

  serializeElementExpr = (OpenUiElement node) {
    final def = library.components[node.typeName];
    if (def != null) {
      final args = [for (final p in def.params) serializeValue(node.props[p.name])];
      while (args.isNotEmpty && args.last == 'null') {
        final idx = args.length - 1;
        if (def.params[idx].required) break;
        args.removeLast();
      }
      return '${node.typeName}(${args.join(', ')})';
    }
    return '${node.typeName}(${[for (final v in node.props.values) serializeValue(v)].join(', ')})';
  };

  final rootExpr = serializeElementExpr(root);
  final rootId = (root.statementId != null && root.statementId!.isNotEmpty) ? root.statementId! : 'root';
  final lines = <String>['$rootId = $rootExpr'];
  for (final stmt in statements) {
    if (stmt.id == rootId) continue;
    lines.add(stmt.text);
  }
  if (stateDeclarations != null) {
    for (final entry in stateDeclarations.entries) {
      if (entry.value == null) continue;
      lines.add('${entry.key} = ${serializeValue(entry.value)}');
    }
  }
  return lines.join('\n');
}
