// OpenUI Lang 1.0 詞法、語法樹、元件結構描述與解析結果模型。
// 依據 thesysdev/openui（MIT License，Copyright (c) 2011-2024 Thesys Inc.）
// 官方規格 `spec/language.md` 與 `@openuidev/lang-core` 參考實作以純 Dart 撰寫，授權條款見同目錄 LICENSE。

/// 資源安全上限：防止超大文本、深層巢狀或重複引用展開拖慢對話頁。
class OpenUiLimits {
  const OpenUiLimits({
    this.maxSourceBytes = 256 * 1024,
    this.maxStatements = 400,
    this.maxExpandedNodes = 400,
    this.maxDepth = 12,
    this.maxChildrenPerNode = 100,
    this.maxEachItems = 400,
    this.maxTableRows = 200,
    this.maxChartPoints = 400,
    this.maxActionTextChars = 2000,
  });

  final int maxSourceBytes;
  final int maxStatements;
  final int maxExpandedNodes;
  final int maxDepth;
  final int maxChildrenPerNode;
  final int maxEachItems;
  final int maxTableRows;
  final int maxChartPoints;
  final int maxActionTextChars;

  static const strict = OpenUiLimits();
}

/// 詞法記號種類（對應 OpenUI Lang 1.0 第 1.3 節）。
enum OpenUiTokenKind {
  newline,
  lParen,
  rParen,
  lBrack,
  rBrack,
  lBrace,
  rBrace,
  comma,
  colon,
  equals,
  trueKw,
  falseKw,
  nullKw,
  eof,
  str,
  numLit,
  ident,
  typeName,
  stateVar,
  dot,
  plus,
  minus,
  star,
  slash,
  percent,
  eqEq,
  notEq,
  greater,
  less,
  greaterEq,
  lessEq,
  andOp,
  orOp,
  notOp,
  question,
  builtinCall,
}

/// 單一詞法記號。
class OpenUiToken {
  const OpenUiToken(this.kind, {this.value, this.raw, this.start});

  final OpenUiTokenKind kind;
  final Object? value;
  final String? raw;
  final int? start;
}

/// 切分後尚未解析右側表達式的原始陳述式。
class OpenUiRawStmt {
  const OpenUiRawStmt({required this.id, required this.idKind, required this.tokens, this.start, this.end});

  final String id;
  final OpenUiTokenKind idKind;
  final List<OpenUiToken> tokens;
  final int? start;
  final int? end;
}

/// 語法樹節點基底。
sealed class OpenUiAst {
  const OpenUiAst();
}

final class OpenUiStrNode extends OpenUiAst {
  const OpenUiStrNode(this.value);
  final String value;
}

final class OpenUiNumNode extends OpenUiAst {
  const OpenUiNumNode(this.value);
  final num value;
}

final class OpenUiBoolNode extends OpenUiAst {
  const OpenUiBoolNode(this.value);
  final bool value;
}

final class OpenUiNullNode extends OpenUiAst {
  const OpenUiNullNode();
}

final class OpenUiArrNode extends OpenUiAst {
  const OpenUiArrNode(this.elements);
  final List<OpenUiAst> elements;
}

final class OpenUiObjNode extends OpenUiAst {
  const OpenUiObjNode(this.entries);
  final List<(String, OpenUiAst)> entries;
}

final class OpenUiRefNode extends OpenUiAst {
  const OpenUiRefNode(this.name);
  final String name;
}

final class OpenUiPlaceholderNode extends OpenUiAst {
  const OpenUiPlaceholderNode(this.name);
  final String name;
}

final class OpenUiStateRefNode extends OpenUiAst {
  const OpenUiStateRefNode(this.name);
  final String name;
}

enum OpenUiRuntimeRefKind { query, mutation }

final class OpenUiRuntimeRefNode extends OpenUiAst {
  const OpenUiRuntimeRefNode(this.name, this.refKind);
  final String name;
  final OpenUiRuntimeRefKind refKind;
}

final class OpenUiBinOpNode extends OpenUiAst {
  const OpenUiBinOpNode(this.op, this.left, this.right);
  final String op;
  final OpenUiAst left;
  final OpenUiAst right;
}

final class OpenUiUnaryOpNode extends OpenUiAst {
  const OpenUiUnaryOpNode(this.op, this.operand);
  final String op;
  final OpenUiAst operand;
}

final class OpenUiTernaryNode extends OpenUiAst {
  const OpenUiTernaryNode(this.cond, this.thenBranch, this.elseBranch);
  final OpenUiAst cond;
  final OpenUiAst thenBranch;
  final OpenUiAst elseBranch;
}

final class OpenUiMemberNode extends OpenUiAst {
  const OpenUiMemberNode(this.object, this.field);
  final OpenUiAst object;
  final String field;
}

final class OpenUiIndexNode extends OpenUiAst {
  const OpenUiIndexNode(this.object, this.index);
  final OpenUiAst object;
  final OpenUiAst index;
}

final class OpenUiAssignNode extends OpenUiAst {
  const OpenUiAssignNode(this.target, this.value);
  final String target;
  final OpenUiAst value;
}

final class OpenUiCompNode extends OpenUiAst {
  OpenUiCompNode({
    required this.name,
    required this.args,
    this.mappedProps,
    this.isFunctionCall = false,
    this.componentId,
  });

  final String name;
  final List<OpenUiAst> args;
  final Map<String, OpenUiAst>? mappedProps;

  /// `@Name(...)` 且非內建函式／內建動作步驟時為 true。
  final bool isFunctionCall;
  String? componentId;

  OpenUiCompNode copyWith({
    List<OpenUiAst>? args,
    Map<String, OpenUiAst>? mappedProps,
    bool? isFunctionCall,
    String? componentId,
  }) => OpenUiCompNode(
    name: name,
    args: args ?? this.args,
    mappedProps: mappedProps ?? this.mappedProps,
    isFunctionCall: isFunctionCall ?? this.isFunctionCall,
    componentId: componentId ?? this.componentId,
  );
}

/// 判斷是否為需留到執行期求值的動態表達式節點。
bool isOpenUiRuntimeExpr(OpenUiAst node) => switch (node) {
  OpenUiStateRefNode() ||
  OpenUiRuntimeRefNode() ||
  OpenUiBinOpNode() ||
  OpenUiUnaryOpNode() ||
  OpenUiTernaryNode() ||
  OpenUiMemberNode() ||
  OpenUiIndexNode() ||
  OpenUiAssignNode() => true,
  _ => false,
};

/// 深度走訪 AST。
void walkOpenUiAst(OpenUiAst root, void Function(OpenUiAst node) visit) {
  void walk(OpenUiAst current) {
    visit(current);
    switch (current) {
      case OpenUiCompNode(:final args, :final mappedProps):
        for (final arg in args) {
          walk(arg);
        }
        if (mappedProps != null) {
          for (final value in mappedProps.values) {
            walk(value);
          }
        }
      case OpenUiArrNode(:final elements):
        for (final el in elements) {
          walk(el);
        }
      case OpenUiObjNode(:final entries):
        for (final (_, value) in entries) {
          walk(value);
        }
      case OpenUiBinOpNode(:final left, :final right):
        walk(left);
        walk(right);
      case OpenUiUnaryOpNode(:final operand):
        walk(operand);
      case OpenUiTernaryNode(:final cond, :final thenBranch, :final elseBranch):
        walk(cond);
        walk(thenBranch);
        walk(elseBranch);
      case OpenUiMemberNode(:final object):
        walk(object);
      case OpenUiIndexNode(:final object, :final index):
        walk(object);
        walk(index);
      case OpenUiAssignNode(:final value):
        walk(value);
      default:
        break;
    }
  }

  walk(root);
}

/// 將執行期純值轉為字面量 AST（供 `@Each` 變數替換與預設值回填使用）。
OpenUiAst toOpenUiLiteralAst(Object? value) {
  if (value == null) return const OpenUiNullNode();
  if (value is String) return OpenUiStrNode(value);
  if (value is num) return OpenUiNumNode(normalizeOpenUiNum(value));
  if (value is bool) return OpenUiBoolNode(value);
  if (value is List) {
    return OpenUiArrNode([for (final item in value) toOpenUiLiteralAst(item)]);
  }
  if (value is Map) {
    return OpenUiObjNode([for (final entry in value.entries) ('${entry.key}', toOpenUiLiteralAst(entry.value))]);
  }
  return const OpenUiNullNode();
}

/// 若 AST 完全由字面量組成，傳回 `(true, value)`；若含引用或運算則傳回 `(false, null)`。
(bool, Object?) tryExtractOpenUiLiteral(OpenUiAst node) => switch (node) {
  OpenUiStrNode(:final value) => (true, value),
  OpenUiNumNode(:final value) => (true, value),
  OpenUiBoolNode(:final value) => (true, value),
  OpenUiNullNode() => (true, null),
  OpenUiArrNode(:final elements) => () {
    final out = <Object?>[];
    for (final el in elements) {
      final (ok, v) = tryExtractOpenUiLiteral(el);
      if (!ok) return (false, null);
      out.add(v);
    }
    return (true, out);
  }(),
  OpenUiObjNode(:final entries) => () {
    final out = <String, Object?>{};
    for (final (k, el) in entries) {
      final (ok, v) = tryExtractOpenUiLiteral(el);
      if (!ok) return (false, null);
      out[k] = v;
    }
    return (true, out);
  }(),
  _ => (false, null),
};

/// 統一數字表示：有限整數值轉為 `int`（確保在原生 VM 與 Web 上字串化與 JSON 輸出一致，不出現 `5.0` 或 `-0.0`）。
num normalizeOpenUiNum(num value) {
  if (value is int) return value;
  final d = value.toDouble();
  if (d.isNaN || d.isInfinite) return 0;
  if (d == 0) return 0;
  if (d == d.truncateToDouble() && d.abs() <= 9007199254740991) {
    return d.toInt();
  }
  return d;
}

/// 依 ECMA-262 Number::toString 輸出數字字串。
String openUiNumToString(num value) => '${normalizeOpenUiNum(value)}';

/// 陳述式分類（第 2.1 節）。
enum OpenUiStmtKind { value, state, query, mutation }

class OpenUiStatement {
  const OpenUiStatement({required this.kind, required this.id, required this.expr, this.callArgs = const []});

  final OpenUiStmtKind kind;
  final String id;
  final OpenUiAst expr;
  final List<OpenUiAst> callArgs;
}

/// 具現化後的元件節點（`props` 內可能仍含有動態 AST 節點，待求值階段解出）。
class OpenUiElement {
  OpenUiElement({
    required this.typeName,
    required this.props,
    this.partial = false,
    this.hasDynamicProps = false,
    this.statementId,
    this.componentId,
    this.pendingChildren = 0,
  });

  final String typeName;
  final Map<String, Object?> props;
  final bool partial;
  final bool hasDynamicProps;
  String? statementId;
  final String? componentId;
  final int pendingChildren;

  OpenUiElement copyWith({
    Map<String, Object?>? props,
    bool? partial,
    bool? hasDynamicProps,
    String? statementId,
    int? pendingChildren,
  }) => OpenUiElement(
    typeName: typeName,
    props: props ?? this.props,
    partial: partial ?? this.partial,
    hasDynamicProps: hasDynamicProps ?? this.hasDynamicProps,
    statementId: statementId ?? this.statementId,
    componentId: componentId,
    pendingChildren: pendingChildren ?? this.pendingChildren,
  );
}

/// 雙向綁定標記（`$binding`）。
class OpenUiReactiveAssign {
  const OpenUiReactiveAssign({required this.target, required this.expr});

  final String target;
  final OpenUiAst expr;
}

/// 動作步驟種類。
enum OpenUiActionStepKind { toAssistant, openUrl, setState, resetState, runStatement, custom }

/// 單一動作步驟。
class OpenUiActionStep {
  const OpenUiActionStep({
    required this.kind,
    this.message,
    this.hasContext = false,
    this.context,
    this.url,
    this.target,
    this.valueAst,
    this.targets = const [],
    this.statementId,
    this.refKind,
    this.customName,
    this.customParams = const {},
    this.fromRealCall = true,
  });

  final OpenUiActionStepKind kind;
  final String? message;
  final bool hasContext;
  final Object? context;
  final String? url;
  final String? target;
  final OpenUiAst? valueAst;
  final List<String> targets;
  final String? statementId;
  final OpenUiRuntimeRefKind? refKind;
  final String? customName;
  final Map<String, Object?> customParams;
  final bool fromRealCall;
}

/// 求值後的動作清單（`Action([...])` 或單一 `@Step(...)`）。
class OpenUiActionPlan {
  const OpenUiActionPlan(this.steps);
  final List<OpenUiActionStep> steps;
}

/// 查詢陳述式中繼資料（本插件只解析並取 `defaultsAst`，不執行外部工具）。
class OpenUiQueryStatement {
  const OpenUiQueryStatement({
    required this.statementId,
    this.toolAst,
    this.argsAst,
    this.defaultsAst,
    this.refreshAst,
    this.deps = const [],
    this.waitFor = const [],
  });

  final String statementId;
  final OpenUiAst? toolAst;
  final OpenUiAst? argsAst;
  final OpenUiAst? defaultsAst;
  final OpenUiAst? refreshAst;
  final List<String> deps;
  final List<String> waitFor;
}

/// 變更陳述式中繼資料（本插件只解析並維持 idle 狀態，不執行外部工具）。
class OpenUiMutationStatement {
  const OpenUiMutationStatement({required this.statementId, this.toolAst, this.argsAst});

  final String statementId;
  final OpenUiAst? toolAst;
  final OpenUiAst? argsAst;
}

/// 錯誤紀錄（對應第 8.2、8.3 節）。
class OpenUiError {
  const OpenUiError({
    required this.source,
    required this.code,
    required this.message,
    this.statementId,
    this.component,
    this.path,
    this.severity,
    this.hint,
  });

  final String source; // "parser" | "runtime"
  final String code;
  final String message;
  final String? statementId;
  final String? component;
  final String? path;
  final String? severity; // "warning" when non-fatal fallback no-root
  final String? hint;
}

/// 解析階段產物。
class OpenUiParseResult {
  const OpenUiParseResult({
    required this.root,
    this.rootExpression,
    required this.incomplete,
    required this.unresolved,
    required this.orphaned,
    required this.statementCount,
    required this.errors,
    required this.stateDeclarations,
    required this.queryStatements,
    required this.mutationStatements,
    this.exceededLimit,
  });

  final OpenUiElement? root;
  final OpenUiAst? rootExpression;
  final bool incomplete;
  final List<String> unresolved;
  final List<String> orphaned;
  final int statementCount;
  final List<OpenUiError> errors;
  final Map<String, Object?> stateDeclarations;
  final List<OpenUiQueryStatement> queryStatements;
  final List<OpenUiMutationStatement> mutationStatements;
  final String? exceededLimit;

  factory OpenUiParseResult.empty({bool incomplete = true, String? exceededLimit}) => OpenUiParseResult(
    root: null,
    incomplete: incomplete,
    unresolved: const [],
    orphaned: const [],
    statementCount: 0,
    errors: const [],
    stateDeclarations: const {},
    queryStatements: const [],
    mutationStatements: const [],
    exceededLimit: exceededLimit,
  );
}

/// 參數規格（由 JSON Schema 編譯而來，用於位置參數對映與型別檢查）。
class OpenUiParamDef {
  const OpenUiParamDef({
    required this.name,
    this.required = false,
    this.hasDefault = false,
    this.defaultValue,
    this.schema,
    this.bindable = false,
  });

  final String name;
  final bool required;
  final bool hasDefault;
  final Object? defaultValue;
  final Map<String, Object?>? schema;
  final bool bindable;
}

enum OpenUiCallKind { function, action }

class OpenUiCallDef {
  const OpenUiCallDef({
    required this.kind,
    required this.params,
    this.isBuiltin = false,
    this.isLazy = false,
    this.paramsSchema,
    this.returnsSchema,
  });

  final OpenUiCallKind kind;
  final List<OpenUiParamDef> params;
  final bool isBuiltin;
  final bool isLazy;
  final Map<String, Object?>? paramsSchema;
  final Map<String, Object?>? returnsSchema;
}

/// 元件規格。
class OpenUiComponentDef {
  const OpenUiComponentDef({required this.name, required this.params});
  final String name;
  final List<OpenUiParamDef> params;
}

/// 編譯後的元件庫 Schema（可供解析器與求值器共用）。
class OpenUiCompiledLibrary {
  const OpenUiCompiledLibrary({required this.components, required this.calls, this.rootNames = const []});

  final Map<String, OpenUiComponentDef> components;
  final Map<String, OpenUiCallDef> calls;

  /// 無 `root` 陳述式時允許作為備援入口的根元件名稱（依序比對第一個呼叫該元件的 value 陳述式）。
  final List<String> rootNames;

  bool hasComponent(String name) => components.containsKey(name);
}
