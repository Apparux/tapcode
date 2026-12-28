// OpenUI Lang 1.0 內建函式、型別與表單驗證、響應式狀態庫與語法樹求值引擎。
// 依據 thesysdev/openui（MIT License，Copyright (c) 2011-2024 Thesys Inc.）
// `spec/language.md` 第 3、5、6、8 節實作，授權條款見同目錄 LICENSE。

import 'dart:math' as math;

import 'openui_ast.dart';

/// 保留的陳述式級呼叫名稱（不可當作一般元件或行內值呼叫）。
const Set<String> openUiReservedCalls = {'Query', 'Mutation'};

bool isOpenUiReservedCall(String name) => openUiReservedCalls.contains(name);

/// 供結構驗證使用的無效標記單例。
final Object openUiInvalidValue = Object();

// ─────────────────────────────────────────────────────────────────────────────
// ECMA-262 相容型別轉換、鬆散相等與字串排序
// ─────────────────────────────────────────────────────────────────────────────

num _jsParseNumberRaw(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return 0;
  if (s.startsWith('0x') || s.startsWith('0X')) {
    final hex = int.tryParse(s.substring(2), radix: 16);
    return hex ?? double.nan;
  }
  return num.tryParse(s) ?? double.nan;
}

/// 依 `spec/language.md` 3.1 `toNumber` 轉換（不產生 NaN，無法解析時為 0）。
num openUiToNumber(Object? val) {
  if (val is num) {
    if (val.isNaN || val.isInfinite) return 0;
    return normalizeOpenUiNum(val);
  }
  if (val is String) {
    final parsed = _jsParseNumberRaw(val);
    if (parsed.isNaN || parsed.isInfinite) return 0;
    return normalizeOpenUiNum(parsed);
  }
  if (val is bool) return val ? 1 : 0;
  return 0;
}

/// 依 JavaScript `ToBoolean` 判定真值（陣列、物件與元件實例皆為 true）。
bool openUiToBool(Object? val) {
  if (val == null) return false;
  if (val is bool) return val;
  if (val is num) return val != 0 && !val.isNaN;
  if (val is String) return val.isNotEmpty;
  return true;
}

/// 依 ECMA-262 `IsLooselyEqual` 判定 `==`。
bool openUiLooseEquals(Object? a, Object? b) {
  if (a == null && b == null) return true;
  if (a == null || b == null) return false;
  if (a is bool) return openUiLooseEquals(a ? 1 : 0, b);
  if (b is bool) return openUiLooseEquals(a, b ? 1 : 0);
  if (a is num && b is num) {
    if (a.isNaN || b.isNaN) return false;
    return a == b;
  }
  if (a is String && b is String) return a == b;
  if (a is num && b is String) {
    final bn = _jsParseNumberRaw(b);
    return !a.isNaN && !bn.isNaN && a == bn;
  }
  if (a is String && b is num) {
    final an = _jsParseNumberRaw(a);
    return !an.isNaN && !b.isNaN && an == b;
  }
  return identical(a, b);
}

/// 將值轉為顯示／拼接字串（null 為 `""`，數字依 ECMA-262 去除整數尾端 `.0`）。
String openUiValueToString(Object? val) {
  if (val == null) return '';
  if (val is String) return val;
  if (val is num) return openUiNumToString(val);
  if (val is bool) return val ? 'true' : 'false';
  return '$val';
}

/// 依 CLDR／ECMAScript 預設 `localeCompare` 三級權重（基底字母 → 變音符號 → 小寫先於大寫）比較字串。
int openUiLocaleCompare(String a, String b) {
  if (a == b) return 0;
  final ar = a.runes.toList(growable: false);
  final br = b.runes.toList(growable: false);
  final minLen = math.min(ar.length, br.length);

  var secondaryDiff = 0;
  var tertiaryDiff = 0;

  for (var i = 0; i < minLen; i++) {
    final (aBase, aAcc, aCase) = _collationWeights(ar[i]);
    final (bBase, bAcc, bCase) = _collationWeights(br[i]);
    if (aBase != bBase) return aBase.compareTo(bBase);
    if (secondaryDiff == 0 && aAcc != bAcc) secondaryDiff = aAcc.compareTo(bAcc);
    if (tertiaryDiff == 0 && aCase != bCase) tertiaryDiff = aCase.compareTo(bCase);
  }
  if (ar.length != br.length) return ar.length.compareTo(br.length);
  if (secondaryDiff != 0) return secondaryDiff;
  return tertiaryDiff;
}

(int, int, int) _collationWeights(int rune) {
  // ASCII 大寫 A-Z
  if (rune >= 0x41 && rune <= 0x5A) return (rune + 0x20, 0, 1);
  // ASCII 小寫 a-z
  if (rune >= 0x61 && rune <= 0x7A) return (rune, 0, 0);
  // Latin-1 常見重音字母折疊
  if (rune >= 0xC0 && rune <= 0xFF) {
    final isUpper = rune <= 0xDE && rune != 0xDF;
    final lower = isUpper ? (rune + 0x20) : rune;
    final base = switch (lower) {
      >= 0xE0 && <= 0xE6 => 0x61, // a
      0xE7 => 0x63, // c
      >= 0xE8 && <= 0xEB => 0x65, // e
      >= 0xEC && <= 0xEF => 0x69, // i
      0xF0 => 0x64, // d
      0xF1 => 0x6E, // n
      >= 0xF2 && <= 0xF6 || 0xF8 => 0x6F, // o
      >= 0xF9 && <= 0xFC => 0x75, // u
      0xFD || 0xFF => 0x79, // y
      _ => lower,
    };
    final accent = base == lower ? 0 : (lower - base + 1);
    return (base, accent, isUpper ? 1 : 0);
  }
  return (rune, 0, 0);
}

// ─────────────────────────────────────────────────────────────────────────────
// 內建函式與動作註冊表（第 3.4、6.3 節）
// ─────────────────────────────────────────────────────────────────────────────

Object? _getObjectMember(Object? item, String field) {
  if (item is Map) return item[field];
  if (item is List) {
    if (field == 'length') return item.length;
    final idx = int.tryParse(field);
    if (idx != null && idx >= 0 && idx < item.length && '$idx' == field) return item[idx];
  }
  return null;
}

Object? _resolveDotField(Object? obj, String path) {
  if (path.isEmpty || obj == null) return null;
  if (!path.contains('.')) {
    return _getObjectMember(obj, path);
  }
  Object? cur = obj;
  for (final part in path.split('.')) {
    if (cur == null) return null;
    cur = _getObjectMember(cur, part);
  }
  return cur;
}

Object _elementwiseNum(Object? value, num Function(num n) fn) {
  if (value is List) {
    return [for (final item in value) _elementwiseNum(item, fn)];
  }
  return normalizeOpenUiNum(fn(openUiToNumber(value)));
}

num _jsRound(num x) {
  final d = x.toDouble();
  if (d.isNaN || d.isInfinite || d == 0) return 0;
  return (d + 0.5).floor();
}

bool _isNumericForSort(Object? v) {
  if (v is num) return !v.isNaN;
  if (v is String && v.isNotEmpty) {
    final parsed = _jsParseNumberRaw(v);
    return !parsed.isNaN;
  }
  return false;
}

typedef OpenUiBuiltinFn = Object? Function(Map<String, Object?> args);

final Map<String, ({List<String> params, bool lazy, OpenUiBuiltinFn? fn})> openUiBuiltinFunctions = {
  'Count': (
    params: const ['array'],
    lazy: false,
    fn: (args) {
      final arr = args['array'];
      return arr is List ? arr.length : 0;
    },
  ),
  'First': (
    params: const ['array'],
    lazy: false,
    fn: (args) {
      final arr = args['array'];
      return arr is List && arr.isNotEmpty ? arr.first : null;
    },
  ),
  'Last': (
    params: const ['array'],
    lazy: false,
    fn: (args) {
      final arr = args['array'];
      return arr is List && arr.isNotEmpty ? arr.last : null;
    },
  ),
  'Sum': (
    params: const ['numbers'],
    lazy: false,
    fn: (args) {
      final arr = args['numbers'];
      if (arr is! List) return 0;
      num acc = 0;
      for (final item in arr) {
        acc += openUiToNumber(item);
      }
      return normalizeOpenUiNum(acc);
    },
  ),
  'Avg': (
    params: const ['numbers'],
    lazy: false,
    fn: (args) {
      final arr = args['numbers'];
      if (arr is! List || arr.isEmpty) return 0;
      num acc = 0;
      for (final item in arr) {
        acc += openUiToNumber(item);
      }
      return normalizeOpenUiNum(acc / arr.length);
    },
  ),
  'Min': (
    params: const ['numbers'],
    lazy: false,
    fn: (args) {
      final arr = args['numbers'];
      if (arr is! List || arr.isEmpty) return 0;
      var best = openUiToNumber(arr.first);
      for (var i = 1; i < arr.length; i++) {
        final cur = openUiToNumber(arr[i]);
        if (cur < best) best = cur;
      }
      return normalizeOpenUiNum(best);
    },
  ),
  'Max': (
    params: const ['numbers'],
    lazy: false,
    fn: (args) {
      final arr = args['numbers'];
      if (arr is! List || arr.isEmpty) return 0;
      var best = openUiToNumber(arr.first);
      for (var i = 1; i < arr.length; i++) {
        final cur = openUiToNumber(arr[i]);
        if (cur > best) best = cur;
      }
      return normalizeOpenUiNum(best);
    },
  ),
  'Sort': (
    params: const ['array', 'field', 'direction'],
    lazy: false,
    fn: (args) {
      final arr = args['array'];
      if (arr is! List) return arr;
      final f = openUiValueToString(args['field']);
      final desc = openUiValueToString(args['direction'] ?? 'asc') == 'desc';
      final indexed = [for (var i = 0; i < arr.length; i++) (i, arr[i])];
      indexed.sort((a, b) {
        final av = f.isNotEmpty ? _resolveDotField(a.$2, f) : a.$2;
        final bv = f.isNotEmpty ? _resolveDotField(b.$2, f) : b.$2;
        int cmp;
        if (_isNumericForSort(av) && _isNumericForSort(bv)) {
          final diff = openUiToNumber(av).compareTo(openUiToNumber(bv));
          cmp = desc ? -diff : diff;
        } else {
          final sc = openUiLocaleCompare(openUiValueToString(av), openUiValueToString(bv));
          cmp = desc ? -sc : sc;
        }
        return cmp != 0 ? cmp : a.$1.compareTo(b.$1);
      });
      return [for (final entry in indexed) entry.$2];
    },
  ),
  'Filter': (
    params: const ['array', 'field', 'operator', 'value'],
    lazy: false,
    fn: (args) {
      final arr = args['array'];
      if (arr is! List) return const <Object?>[];
      final f = openUiValueToString(args['field']);
      final op = args['operator'] == null ? '==' : openUiValueToString(args['operator']);
      final target = args['value'];
      final out = <Object?>[];
      for (final item in arr) {
        final v = f.isNotEmpty ? _resolveDotField(item, f) : item;
        final matched = switch (op) {
          '==' => openUiLooseEquals(v, target),
          '!=' => !openUiLooseEquals(v, target),
          '>' => openUiToNumber(v) > openUiToNumber(target),
          '<' => openUiToNumber(v) < openUiToNumber(target),
          '>=' => openUiToNumber(v) >= openUiToNumber(target),
          '<=' => openUiToNumber(v) <= openUiToNumber(target),
          'contains' => openUiValueToString(v).contains(openUiValueToString(target)),
          _ => false,
        };
        if (matched) out.add(item);
      }
      return out;
    },
  ),
  'Round': (
    params: const ['number', 'decimals'],
    lazy: false,
    fn: (args) {
      final d = args['decimals'] != null ? openUiToNumber(args['decimals']).toInt() : 0;
      final factor = math.pow(10, d);
      return _elementwiseNum(args['number'], (n) => _jsRound(n * factor) / factor);
    },
  ),
  'Abs': (params: const ['number'], lazy: false, fn: (args) => _elementwiseNum(args['number'], (n) => n.abs())),
  'Floor': (params: const ['number'], lazy: false, fn: (args) => _elementwiseNum(args['number'], (n) => n.floor())),
  'Ceil': (params: const ['number'], lazy: false, fn: (args) => _elementwiseNum(args['number'], (n) => n.ceil())),
  'Each': (params: const ['array', 'varName', 'template'], lazy: true, fn: null),
};

const Map<String, ({List<String> params, bool lazy})> openUiBuiltinSteps = {
  'Run': (params: ['ref'], lazy: true),
  'ToAssistant': (params: ['message', 'context'], lazy: false),
  'OpenUrl': (params: ['url'], lazy: false),
  'Set': (params: ['variable', 'value'], lazy: true),
  'Reset': (params: ['variable'], lazy: true),
};

final Map<String, OpenUiCallDef> openUiBuiltinCalls = {
  for (final entry in openUiBuiltinFunctions.entries)
    entry.key: OpenUiCallDef(
      kind: OpenUiCallKind.function,
      params: [for (final p in entry.value.params) OpenUiParamDef(name: p)],
      isBuiltin: true,
      isLazy: entry.value.lazy,
    ),
  for (final entry in openUiBuiltinSteps.entries)
    entry.key: OpenUiCallDef(
      kind: OpenUiCallKind.action,
      params: [for (final p in entry.value.params) OpenUiParamDef(name: p)],
      isBuiltin: true,
      isLazy: entry.value.lazy,
    ),
  'Action': const OpenUiCallDef(
    kind: OpenUiCallKind.action,
    params: [OpenUiParamDef(name: 'steps', required: true)],
    isBuiltin: true,
    isLazy: true,
  ),
};

bool isOpenUiBuiltin(String name) => openUiBuiltinCalls.containsKey(name);

bool isOpenUiBuiltinStep(String name) => openUiBuiltinCalls[name]?.kind == OpenUiCallKind.action;

// ─────────────────────────────────────────────────────────────────────────────
// JSON Schema 驗證與錯誤訊息（第 8 節）
// ─────────────────────────────────────────────────────────────────────────────

class OpenUiSchemaValidationContext {
  OpenUiSchemaValidationContext({required this.errors, required this.partial, this.library, this.currentStatementId});

  final List<OpenUiError> errors;
  final bool partial;
  final OpenUiCompiledLibrary? library;
  String? currentStatementId;
}

String _jsTypeOf(Object? value) {
  if (value == null) return 'object';
  if (value is List) return 'array';
  if (value is String) return 'string';
  if (value is num) return 'number';
  if (value is bool) return 'boolean';
  return 'object';
}

String? _schemaRefName(Map<String, Object?> s) {
  final ref = s[r'$ref'];
  return ref is String ? ref.split('/').last : null;
}

bool _isCompositeSchema(Map<String, Object?> s) =>
    s.containsKey(r'$ref') || s.containsKey('anyOf') || s.containsKey('oneOf') || s.containsKey('allOf');

({String? expectedType, List<Object?>? enumValues}) getOpenUiScalarTypeInfo(Map<String, Object?> s) {
  final enumList = s['enum'];
  if (enumList is List) return (expectedType: null, enumValues: enumList.cast<Object?>());
  if (s.containsKey('const')) return (expectedType: null, enumValues: <Object?>[s['const']]);
  return switch (s['type']) {
    'string' => (expectedType: 'string', enumValues: null),
    'number' || 'integer' => (expectedType: 'number', enumValues: null),
    'boolean' => (expectedType: 'boolean', enumValues: null),
    _ => (expectedType: null, enumValues: null),
  };
}

bool allowsOpenUiNull(Object? property) {
  if (property is! Map) return false;
  final type = property['type'];
  if (type == 'null' || (type is List && type.contains('null'))) return true;
  if (property.containsKey('const') && property['const'] == null) return true;
  final enumList = property['enum'];
  if (enumList is List && enumList.contains(null)) return true;
  final options = property['anyOf'] ?? property['oneOf'];
  if (options is List) return options.any(allowsOpenUiNull);
  return false;
}

(bool, Object?) getOpenUiSchemaDefault(Object? property) {
  if (property is Map && property.containsKey('default')) {
    return (true, property['default']);
  }
  return (false, null);
}

String buildOpenUiParamsSignature(String component, List<OpenUiParamDef> params) {
  final parts = <String>[];
  for (final p in params) {
    final marked = p.required ? '${p.name}*' : p.name;
    final type = _getTypeFromSchema(p.schema);
    parts.add(type != null ? '$marked: $type' : marked);
  }
  return '$component(${parts.join(', ')})';
}

String? _getTypeFromSchema(Map<String, Object?>? property) {
  if (property == null) return null;
  final ref = _schemaRefName(property);
  if (ref != null) return ref;
  final leaf = getOpenUiScalarTypeInfo(property);
  if (leaf.enumValues != null) {
    return leaf.enumValues!.map(_jsonScalarText).join('|');
  }
  if (leaf.expectedType != null) return leaf.expectedType;
  final t = property['type'];
  return t is String ? t : null;
}

String _jsonScalarText(Object? v) {
  if (v is String) return '"$v"';
  if (v is num) return openUiNumToString(v);
  return '$v';
}

void pushOpenUiValidationError(
  OpenUiSchemaValidationContext ctx, {
  required String code,
  required String component,
  required String path,
  required String message,
  String? severity,
}) {
  ctx.errors.add(
    OpenUiError(
      source: 'parser',
      code: code,
      component: component,
      path: path.isEmpty ? null : path,
      message: message,
      statementId: ctx.currentStatementId,
      severity: severity,
    ),
  );
}

Object? resolveOpenUiInvalidValue({required bool required, required bool hasDefault, required Object? defaultValue}) {
  if (hasDefault) return defaultValue;
  return required ? openUiInvalidValue : const _OmitProp();
}

class _OmitProp {
  const _OmitProp();
}

bool isOpenUiOmittedProp(Object? v) => v is _OmitProp;

List<String?> _slotRefNames(Map<String, Object?> s) {
  final raw = s['anyOf'] ?? s['oneOf'];
  if (raw is List) {
    return [for (final item in raw) item is Map ? _schemaRefName(item.cast<String, Object?>()) : null];
  }
  return [_schemaRefName(s)];
}

bool _isOnlyComponentSlot(Map<String, Object?> s, OpenUiSchemaValidationContext ctx) {
  final lib = ctx.library;
  if (lib == null) return false;
  final names = _slotRefNames(s);
  return names.isNotEmpty && names.every((n) => n != null && lib.hasComponent(n));
}

/// 遞迴驗證具現化後的值是否符合 JSON Schema，並依規格第 8.2、8.4 節裁剪或回報。
Object? validateOpenUiSchemaValue(
  Object? value,
  Object? schema,
  String component,
  String path,
  OpenUiSchemaValidationContext ctx,
) {
  if (schema is! Map) return value;
  final s = schema.cast<String, Object?>();
  if (value == null) return null;
  if (value is OpenUiAst) return value;
  if (value is OpenUiElement) {
    if (_isCompositeSchema(s)) return value;
    if (s['type'] is String || s['enum'] is List || s.containsKey('const')) {
      final expected = s['type'] is String ? (s['type']! as String) : 'a literal value';
      pushOpenUiValidationError(
        ctx,
        code: 'type-mismatch',
        component: component,
        path: path,
        message: 'field "$path" expects $expected but got component "${value.typeName}"',
      );
      return openUiInvalidValue;
    }
    return value;
  }
  if (_isCompositeSchema(s)) {
    if (!_isOnlyComponentSlot(s, ctx)) return value;
    final actual = value is List
        ? 'array'
        : value is Map
        ? 'plain object'
        : _jsTypeOf(value);
    pushOpenUiValidationError(
      ctx,
      code: 'type-mismatch',
      component: component,
      path: path,
      message: 'field "$path" expects ${_slotRefNames(s).join(' | ')} but got $actual',
    );
    return openUiInvalidValue;
  }

  final type = s['type'];
  if (type == 'object') {
    if (value is! Map || value is OpenUiActionPlan || value is OpenUiReactiveAssign) {
      pushOpenUiValidationError(
        ctx,
        code: 'type-mismatch',
        component: component,
        path: path,
        message: 'field "$path" expects object but got ${_jsTypeOf(value)}',
      );
      return openUiInvalidValue;
    }
    final obj = value.cast<String, Object?>();
    Map<String, Object?>? out;
    final props = s['properties'] is Map
        ? (s['properties']! as Map).cast<String, Object?>()
        : const <String, Object?>{};
    final requiredKeys = s['required'] is List ? (s['required']! as List).cast<String>() : const <String>[];
    var invalid = false;

    if (!ctx.partial) {
      for (final key in requiredKeys) {
        final present = obj.containsKey(key);
        final keySchema = props[key] ?? s['additionalProperties'];
        if (present && obj[key] == null && allowsOpenUiNull(keySchema)) continue;
        if (!present || obj[key] == null) {
          final (hasDef, defVal) = getOpenUiSchemaDefault(keySchema);
          if (hasDef) {
            (out ??= Map<String, Object?>.of(obj))[key] = defVal;
            continue;
          }
          pushOpenUiValidationError(
            ctx,
            code: present ? 'null-required' : 'missing-required',
            component: component,
            path: '$path/$key',
            message: present ? 'required field "$path/$key" cannot be null' : 'missing required field "$path/$key"',
          );
          invalid = true;
        }
      }
    }

    for (final key in props.keys) {
      if (!obj.containsKey(key)) continue;
      final sub = props[key];
      var next = validateOpenUiSchemaValue(obj[key], sub, component, '$path/$key', ctx);
      if (identical(next, openUiInvalidValue)) {
        final (hasDef, defVal) = getOpenUiSchemaDefault(sub);
        next = resolveOpenUiInvalidValue(
          required: requiredKeys.contains(key),
          hasDefault: hasDef,
          defaultValue: defVal,
        );
        if (identical(next, openUiInvalidValue)) {
          invalid = true;
          continue;
        }
      }
      if (identical(next, obj[key])) continue;
      out ??= Map<String, Object?>.of(obj);
      if (isOpenUiOmittedProp(next)) {
        out.remove(key);
      } else {
        out[key] = next;
      }
    }
    return invalid ? openUiInvalidValue : (out ?? obj);
  }

  if (type == 'array') {
    if (value is! List) {
      pushOpenUiValidationError(
        ctx,
        code: 'type-mismatch',
        component: component,
        path: path,
        message: 'field "$path" expects array but got ${_jsTypeOf(value)}',
      );
      return openUiInvalidValue;
    }
    final items = s['items'];
    if (items is! Map) return value;
    List<Object?>? out;
    for (var i = 0; i < value.length; i++) {
      final next = validateOpenUiSchemaValue(value[i], items, component, '$path/$i', ctx);
      if (!identical(next, value[i]) && out == null) {
        out = value.sublist(0, i);
      }
      if (out != null && !identical(next, openUiInvalidValue)) {
        out.add(next);
      }
    }
    return out ?? value;
  }

  // 純量／列舉檢查（串流未完成時暫緩列舉比對）
  final leaf = getOpenUiScalarTypeInfo(s);
  if (leaf.expectedType == null && leaf.enumValues == null) return value;
  if (leaf.enumValues != null && ctx.partial) return value;
  final actualType = _jsTypeOf(value);
  if (leaf.enumValues != null) {
    if (actualType == 'string' || actualType == 'number' || actualType == 'boolean') {
      final matched = leaf.enumValues!.any((item) => item == value);
      if (!matched) {
        pushOpenUiValidationError(
          ctx,
          code: 'type-mismatch',
          component: component,
          path: path,
          message:
              'field "$path" expects one of [${leaf.enumValues!.map(_jsonScalarText).join(', ')}] but got ${_jsonScalarText(value)}',
        );
        return openUiInvalidValue;
      }
    }
    return value;
  }
  if (leaf.expectedType != null && leaf.expectedType != actualType) {
    pushOpenUiValidationError(
      ctx,
      code: 'type-mismatch',
      component: component,
      path: path,
      message: 'field "$path" expects ${leaf.expectedType} but got $actualType',
    );
    return openUiInvalidValue;
  }
  return value;
}

// ─────────────────────────────────────────────────────────────────────────────
// 表單欄位驗證規則（第 5.4 節，`state/005-validation-rules`）
// ─────────────────────────────────────────────────────────────────────────────

final RegExp _emailRe = RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$');
final RegExp _jsParseFloatRe = RegExp(r'^\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)');

double? _jsParseFloat(String s) {
  final m = _jsParseFloatRe.firstMatch(s);
  if (m == null) return null;
  return double.tryParse(m.group(1)!);
}

bool _isValidationEmpty(Object? value) {
  if (value == null || value == '') return true;
  if (value is List && value.isEmpty) return true;
  if (value is Map) {
    if (value.containsKey('value')) return _isValidationEmpty(value['value']);
    if (value.isEmpty) return true;
  }
  return false;
}

/// 執行 OpenUI 第 5.4 節結構化驗證規則：全部通過傳回 null，否則傳回第一條失敗原因。
String? validateOpenUiRules(Object? value, Object? rules) {
  if (rules is! Map) return null;
  for (final entry in rules.entries) {
    final key = '${entry.key}';
    final arg = entry.value;
    if (arg == false || arg == null) continue;
    final err = _checkSingleRule(key, value, arg);
    if (err != null) return err;
  }
  return null;
}

String? _checkSingleRule(String rule, Object? value, Object? arg) {
  switch (rule) {
    case 'required':
      if (_isValidationEmpty(value)) return 'This field is required';
      if (value is Map && value.isNotEmpty) {
        final vals = value.values.toList();
        if (vals.every((v) => v is bool) && !vals.any((v) => v == true)) {
          return 'At least one option is required';
        }
      }
      return null;
    case 'email':
      if (_isValidationEmpty(value)) return null;
      if (value is! String || !_emailRe.hasMatch(value)) return 'Please enter a valid email';
      return null;
    case 'url':
      if (_isValidationEmpty(value)) return null;
      if (value is! String) return 'Please enter a valid URL';
      final uri = Uri.tryParse(value);
      if (uri == null || !uri.hasScheme || uri.host.isEmpty) return 'Please enter a valid URL';
      return null;
    case 'numeric':
      if (_isValidationEmpty(value)) return null;
      if (value is num && !value.isNaN) return null;
      if (value is String && value.trim().isNotEmpty && _jsParseFloat(value) != null) return null;
      return 'Must be a number';
    case 'min':
      if (_isValidationEmpty(value)) return null;
      final n = value is num ? value.toDouble() : _jsParseFloat('$value');
      if (n == null || n.isNaN) return null;
      final minVal = openUiToNumber(arg).toDouble();
      return n >= minVal ? null : 'Must be at least $minVal';
    case 'max':
      if (_isValidationEmpty(value)) return null;
      final n = value is num ? value.toDouble() : _jsParseFloat('$value');
      if (n == null || n.isNaN) return null;
      final maxVal = openUiToNumber(arg).toDouble();
      return n <= maxVal ? null : 'Must be no more than $maxVal';
    case 'minLength':
      if (_isValidationEmpty(value) || value is! String) return null;
      final minLen = openUiToNumber(arg).toInt();
      return value.length >= minLen ? null : 'Must be at least $minLen characters';
    case 'maxLength':
      if (_isValidationEmpty(value) || value is! String) return null;
      final maxLen = openUiToNumber(arg).toInt();
      return value.length <= maxLen ? null : 'Must be no more than $maxLen characters';
    case 'pattern':
      if (_isValidationEmpty(value) || value is! String || arg is! String) return null;
      try {
        return RegExp(arg).hasMatch(value) ? null : 'Invalid format';
      } catch (_) {
        return null;
      }
    default:
      return null;
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// `$variable` 響應式狀態庫（第 5.1 節）
// ─────────────────────────────────────────────────────────────────────────────

class OpenUiStore {
  final Map<String, Object?> _state = {};
  final Set<String> _pristine = {};
  Map<String, Object?> _defaults = const {};

  Object? get(String name) => _state[name];

  Map<String, Object?> snapshot() => Map<String, Object?>.unmodifiable(_state);

  /// 初始化或串流更新預設值：僅覆寫尚未被使用者／動作修改過的 pristine 鍵，永不刪除既有鍵。
  void initialize(Map<String, Object?> defaults, [Map<String, Object?> persisted = const {}]) {
    _defaults = Map<String, Object?>.of(defaults);
    for (final entry in persisted.entries) {
      _pristine.remove(entry.key);
      _state[entry.key] = entry.value;
    }
    for (final entry in defaults.entries) {
      if (!_state.containsKey(entry.key)) {
        _state[entry.key] = entry.value;
        _pristine.add(entry.key);
      } else if (_pristine.contains(entry.key)) {
        _state[entry.key] = entry.value;
      }
    }
  }

  /// `@Set($var, value)` 寫入。
  void set(String name, Object? value, {bool pristine = false}) {
    if (pristine) {
      _pristine.add(name);
    } else {
      _pristine.remove(name);
    }
    _state[name] = value;
  }

  /// `@Reset($a, $b, ...)` 恢復宣告預設值（未宣告者恢復為 null）。
  void reset(Iterable<String> targets) {
    for (final name in targets) {
      set(name, _defaults[name], pristine: true);
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// AST 與元件樹求值器（第 3、6 節）
// ─────────────────────────────────────────────────────────────────────────────

typedef OpenUiCustomFn = Object? Function(Map<String, Object?> args);

class OpenUiRuntimeFunction {
  const OpenUiRuntimeFunction({required this.paramsSchema, this.returnsSchema, required this.fn});

  final Map<String, Object?> paramsSchema;
  final Map<String, Object?>? returnsSchema;
  final OpenUiCustomFn fn;
}

class OpenUiEvalEnv {
  OpenUiEvalEnv({
    required this.getState,
    required this.resolveRef,
    this.library,
    this.functions = const {},
    this.actions = const {},
    this.reportError,
    this.limits = OpenUiLimits.strict,
  });

  final Object? Function(String name) getState;
  final Object? Function(String name) resolveRef;
  final OpenUiCompiledLibrary? library;
  final Map<String, OpenUiRuntimeFunction> functions;
  final Map<String, Map<String, Object?>> actions;
  final void Function(String message)? reportError;
  final OpenUiLimits limits;

  OpenUiEvalEnv withChild({Object? Function(String name)? resolveRef, void Function(String message)? reportError}) =>
      OpenUiEvalEnv(
        getState: getState,
        resolveRef: resolveRef ?? this.resolveRef,
        library: library,
        functions: functions,
        actions: actions,
        reportError: reportError ?? this.reportError,
        limits: limits,
      );
}

Map<String, OpenUiAst> mapOpenUiPositionalArgs(List<OpenUiAst> args, List<OpenUiParamDef> params) {
  final named = <String, OpenUiAst>{};
  final count = math.min(args.length, params.length);
  for (var i = 0; i < count; i++) {
    named[params[i].name] = args[i];
  }
  return named;
}

/// 求值單一 AST 節點。
Object? evaluateOpenUiAst(OpenUiAst node, OpenUiEvalEnv env, {bool withSchemaAwareness = false}) {
  switch (node) {
    case OpenUiStrNode(:final value):
      return value;
    case OpenUiNumNode(:final value):
      return normalizeOpenUiNum(value);
    case OpenUiBoolNode(:final value):
      return value;
    case OpenUiNullNode() || OpenUiPlaceholderNode():
      return null;
    case OpenUiStateRefNode(:final name):
      return env.getState(name);
    case OpenUiRefNode(:final name) || OpenUiRuntimeRefNode(:final name):
      return env.resolveRef(name);
    case OpenUiArrNode(:final elements):
      return [for (final el in elements) evaluateOpenUiAst(el, env)];
    case OpenUiObjNode(:final entries):
      return <String, Object?>{for (final (k, v) in entries) k: evaluateOpenUiAst(v, env)};
    case OpenUiAssignNode(:final target, :final value):
      return OpenUiReactiveAssign(target: target, expr: value);

    case OpenUiUnaryOpNode(:final op, :final operand):
      if (op == '!') return !openUiToBool(evaluateOpenUiAst(operand, env));
      if (op == '-') return normalizeOpenUiNum(-openUiToNumber(evaluateOpenUiAst(operand, env)));
      return null;

    case OpenUiTernaryNode(:final cond, :final thenBranch, :final elseBranch):
      return openUiToBool(evaluateOpenUiAst(cond, env))
          ? evaluateOpenUiAst(thenBranch, env, withSchemaAwareness: withSchemaAwareness)
          : evaluateOpenUiAst(elseBranch, env, withSchemaAwareness: withSchemaAwareness);

    case OpenUiBinOpNode(:final op, :final left, :final right):
      if (op == '&&') {
        final lv = evaluateOpenUiAst(left, env);
        return openUiToBool(lv) ? evaluateOpenUiAst(right, env) : lv;
      }
      if (op == '||') {
        final lv = evaluateOpenUiAst(left, env);
        return openUiToBool(lv) ? lv : evaluateOpenUiAst(right, env);
      }
      final lv = evaluateOpenUiAst(left, env);
      final rv = evaluateOpenUiAst(right, env);
      return switch (op) {
        '+' =>
          (lv is String || rv is String)
              ? '${openUiValueToString(lv)}${openUiValueToString(rv)}'
              : normalizeOpenUiNum(openUiToNumber(lv) + openUiToNumber(rv)),
        '-' => normalizeOpenUiNum(openUiToNumber(lv) - openUiToNumber(rv)),
        '*' => normalizeOpenUiNum(openUiToNumber(lv) * openUiToNumber(rv)),
        '/' => () {
          final rn = openUiToNumber(rv);
          return rn == 0 ? 0 : normalizeOpenUiNum(openUiToNumber(lv) / rn);
        }(),
        '%' => () {
          final rn = openUiToNumber(rv);
          return rn == 0 ? 0 : normalizeOpenUiNum(openUiToNumber(lv).remainder(rn));
        }(),
        '==' => openUiLooseEquals(lv, rv),
        '!=' => !openUiLooseEquals(lv, rv),
        '>' => openUiToNumber(lv) > openUiToNumber(rv),
        '<' => openUiToNumber(lv) < openUiToNumber(rv),
        '>=' => openUiToNumber(lv) >= openUiToNumber(rv),
        '<=' => openUiToNumber(lv) <= openUiToNumber(rv),
        _ => null,
      };

    case OpenUiMemberNode(:final object, :final field):
      final obj = evaluateOpenUiAst(object, env);
      if (obj == null) return null;
      if (obj is List) {
        if (field == 'length') return obj.length;
        return [for (final item in obj) _getObjectMember(item, field)];
      }
      return _getObjectMember(obj, field);

    case OpenUiIndexNode(:final object, :final index):
      final obj = evaluateOpenUiAst(object, env);
      final idx = evaluateOpenUiAst(index, env);
      if (obj == null || idx == null) return null;
      if (obj is List) {
        final i = openUiToNumber(idx).toInt();
        return (i >= 0 && i < obj.length) ? obj[i] : null;
      }
      if (obj is Map) return obj[openUiValueToString(idx)];
      return null;

    case OpenUiCompNode():
      final builtin = openUiBuiltinFunctions[node.name];
      if (builtin != null) {
        if (builtin.lazy) {
          return _evaluateEach(node.args, env, withSchemaAwareness: withSchemaAwareness);
        }
        return builtin.fn!(_evaluateCallArgs(node, env));
      }
      if (isOpenUiBuiltinStep(node.name)) {
        return _evaluateBuiltinActionCall(node, env);
      }
      final customFn = env.functions[node.name];
      if (customFn != null) {
        return _callCustomFunction(node.name, customFn, node, env);
      }
      final customActionSchema = env.actions[node.name];
      if (customActionSchema != null) {
        return _evaluateCustomAction(node.name, customActionSchema, node, env);
      }
      if (node.mappedProps != null) {
        final compDef = env.library?.components[node.name];
        final bindableByName = <String, bool>{
          if (compDef != null)
            for (final p in compDef.params) p.name: p.bindable,
        };
        final props = <String, Object?>{};
        for (final entry in node.mappedProps!.entries) {
          final key = entry.key;
          final val = entry.value;
          final isBindable = bindableByName[key] ?? false;
          if (val is OpenUiStateRefNode && withSchemaAwareness && isBindable) {
            props[key] = OpenUiReactiveAssign(target: val.name, expr: const OpenUiStateRefNode(r'$value'));
          } else if (val is OpenUiStateRefNode) {
            props[key] = withSchemaAwareness ? env.getState(val.name) : val;
          } else {
            props[key] = evaluateOpenUiAst(val, env, withSchemaAwareness: withSchemaAwareness);
          }
        }
        var element = OpenUiElement(
          typeName: node.name,
          props: props,
          partial: false,
          hasDynamicProps: true,
          componentId: node.componentId,
        );
        if (withSchemaAwareness) {
          element = _evaluateElementInline(element, env);
        }
        return element;
      }
      return null;
  }
}

Map<String, Object?> _evaluateCallArgs(OpenUiCompNode node, OpenUiEvalEnv env, [List<OpenUiParamDef>? fallbackParams]) {
  final params = fallbackParams ?? openUiBuiltinCalls[node.name]?.params ?? const [];
  final named = node.mappedProps ?? mapOpenUiPositionalArgs(node.args, params);
  return {for (final entry in named.entries) entry.key: evaluateOpenUiAst(entry.value, env)};
}

Map<String, Object?> _callSchemaArgs(OpenUiCompNode node, OpenUiEvalEnv env, Map<String, Object?> paramsSchema) {
  final properties = paramsSchema['properties'] is Map
      ? (paramsSchema['properties']! as Map).cast<String, Object?>()
      : const <String, Object?>{};
  final requiredList = paramsSchema['required'] is List
      ? (paramsSchema['required']! as List).cast<String>()
      : const <String>[];
  final names = properties.keys.toList();
  final args = _evaluateCallArgs(node, env, [for (final n in names) OpenUiParamDef(name: n)]);
  for (final k in args.keys.toList()) {
    if (args[k] == null && !requiredList.contains(k)) {
      args.remove(k);
    }
  }
  return args;
}

bool _missesRequiredCallArg(Map<String, Object?> args, Map<String, Object?> paramsSchema) {
  final requiredList = paramsSchema['required'];
  if (requiredList is! List) return false;
  final props = paramsSchema['properties'] is Map
      ? (paramsSchema['properties']! as Map).cast<String, Object?>()
      : const <String, Object?>{};
  for (final rawKey in requiredList) {
    final key = '$rawKey';
    if (args[key] == null) {
      final (hasDef, _) = getOpenUiSchemaDefault(props[key]);
      if (!hasDef && !(args.containsKey(key) && allowsOpenUiNull(props[key]))) {
        return true;
      }
    }
  }
  return false;
}

Object? _checkRuntimeSchemaValue(
  Object? value,
  Map<String, Object?> schema,
  String name,
  String path,
  OpenUiEvalEnv env, {
  bool strict = false,
}) {
  final vCtx = OpenUiSchemaValidationContext(errors: <OpenUiError>[], partial: false, library: env.library);
  final checked = validateOpenUiSchemaValue(value, schema, name, path, vCtx);
  for (final e in vCtx.errors) {
    env.reportError?.call('@$name: ${e.message}');
  }
  return strict && vCtx.errors.isNotEmpty ? openUiInvalidValue : checked;
}

Object? _callCustomFunction(String name, OpenUiRuntimeFunction def, OpenUiCompNode node, OpenUiEvalEnv env) {
  final raw = _callSchemaArgs(node, env, def.paramsSchema);
  if (_missesRequiredCallArg(raw, def.paramsSchema)) return null;
  final args = _checkRuntimeSchemaValue(raw, def.paramsSchema, name, '', env);
  if (identical(args, openUiInvalidValue) || args is! Map) return null;
  Object? result;
  try {
    result = def.fn(args.cast<String, Object?>());
  } catch (e) {
    env.reportError?.call('@$name threw: $e');
    return null;
  }
  if (def.returnsSchema == null) return result;
  final checked = _checkRuntimeSchemaValue(result, def.returnsSchema!, name, '/returns', env);
  return identical(checked, openUiInvalidValue) ? null : checked;
}

OpenUiActionPlan _evaluateCustomAction(
  String name,
  Map<String, Object?> actionDef,
  OpenUiCompNode node,
  OpenUiEvalEnv env,
) {
  final paramsSchema = actionDef['params'] is Map
      ? (actionDef['params']! as Map).cast<String, Object?>()
      : const <String, Object?>{};
  final raw = _callSchemaArgs(node, env, paramsSchema);
  if (_missesRequiredCallArg(raw, paramsSchema)) return const OpenUiActionPlan([]);
  final checked = _checkRuntimeSchemaValue(raw, paramsSchema, name, '', env, strict: true);
  if (identical(checked, openUiInvalidValue) || checked is! Map) {
    return const OpenUiActionPlan([]);
  }
  return OpenUiActionPlan([
    OpenUiActionStep(
      kind: OpenUiActionStepKind.custom,
      customName: name,
      customParams: checked.cast<String, Object?>(),
    ),
  ]);
}

OpenUiActionPlan _evaluateBuiltinActionCall(OpenUiCompNode node, OpenUiEvalEnv env) {
  if (node.name == 'Action') {
    final list = node.args.isNotEmpty ? evaluateOpenUiAst(node.args.first, env) : const <Object?>[];
    if (list is! List) return const OpenUiActionPlan([]);
    final steps = <OpenUiActionStep>[];
    for (final item in list) {
      if (item is OpenUiActionPlan) {
        for (final s in item.steps) {
          if (s.kind != OpenUiActionStepKind.custom || s.fromRealCall) {
            steps.add(s);
          }
        }
      }
    }
    return OpenUiActionPlan(steps);
  }

  switch (node.name) {
    case 'ToAssistant':
      final args = _evaluateCallArgs(node, env);
      final msg = openUiValueToString(args['message']);
      final ctxVal = args['context'];
      return OpenUiActionPlan([
        OpenUiActionStep(
          kind: OpenUiActionStepKind.toAssistant,
          message: msg,
          hasContext: ctxVal != null,
          context: ctxVal,
        ),
      ]);
    case 'OpenUrl':
      final args = _evaluateCallArgs(node, env);
      return OpenUiActionPlan([
        OpenUiActionStep(kind: OpenUiActionStepKind.openUrl, url: openUiValueToString(args['url'])),
      ]);
    case 'Run':
      if (node.args.isEmpty || node.args.first is! OpenUiRuntimeRefNode) {
        return const OpenUiActionPlan([]);
      }
      final ref = node.args.first as OpenUiRuntimeRefNode;
      return OpenUiActionPlan([
        OpenUiActionStep(kind: OpenUiActionStepKind.runStatement, statementId: ref.name, refKind: ref.refKind),
      ]);
    case 'Set':
      if (node.args.length < 2 || node.args.first is! OpenUiStateRefNode) {
        return const OpenUiActionPlan([]);
      }
      final target = (node.args.first as OpenUiStateRefNode).name;
      return OpenUiActionPlan([
        OpenUiActionStep(kind: OpenUiActionStepKind.setState, target: target, valueAst: node.args[1]),
      ]);
    case 'Reset':
      final targets = [
        for (final a in node.args)
          if (a is OpenUiStateRefNode) a.name,
      ];
      if (targets.isEmpty) return const OpenUiActionPlan([]);
      return OpenUiActionPlan([OpenUiActionStep(kind: OpenUiActionStepKind.resetState, targets: targets)]);
    default:
      return const OpenUiActionPlan([]);
  }
}

OpenUiAst _substituteLoopRef(OpenUiAst node, String varName, Object? value) => switch (node) {
  OpenUiRefNode(:final name) => name == varName ? toOpenUiLiteralAst(value) : node,
  OpenUiMemberNode(:final object, :final field) => () {
    final subObj = _substituteLoopRef(object, varName, value);
    if (subObj is OpenUiObjNode) {
      for (final (k, v) in subObj.entries) {
        if (k == field) return v;
      }
    }
    return OpenUiMemberNode(subObj, field);
  }(),
  OpenUiIndexNode(:final object, :final index) => OpenUiIndexNode(
    _substituteLoopRef(object, varName, value),
    _substituteLoopRef(index, varName, value),
  ),
  OpenUiBinOpNode(:final op, :final left, :final right) => OpenUiBinOpNode(
    op,
    _substituteLoopRef(left, varName, value),
    _substituteLoopRef(right, varName, value),
  ),
  OpenUiUnaryOpNode(:final op, :final operand) => OpenUiUnaryOpNode(op, _substituteLoopRef(operand, varName, value)),
  OpenUiTernaryNode(:final cond, :final thenBranch, :final elseBranch) => OpenUiTernaryNode(
    _substituteLoopRef(cond, varName, value),
    _substituteLoopRef(thenBranch, varName, value),
    _substituteLoopRef(elseBranch, varName, value),
  ),
  OpenUiArrNode(:final elements) => OpenUiArrNode([for (final e in elements) _substituteLoopRef(e, varName, value)]),
  OpenUiObjNode(:final entries) => OpenUiObjNode([
    for (final (k, v) in entries) (k, _substituteLoopRef(v, varName, value)),
  ]),
  OpenUiCompNode(:final args, :final mappedProps) => node.copyWith(
    args: [for (final a in args) _substituteLoopRef(a, varName, value)],
    mappedProps: mappedProps == null
        ? null
        : {for (final e in mappedProps.entries) e.key: _substituteLoopRef(e.value, varName, value)},
  ),
  OpenUiAssignNode(:final target, :final value) => OpenUiAssignNode(target, _substituteLoopRef(value, varName, value)),
  _ => node,
};

Object? _evaluateEach(List<OpenUiAst> args, OpenUiEvalEnv env, {required bool withSchemaAwareness}) {
  if (args.length < 3) return const <Object?>[];
  final arr = evaluateOpenUiAst(args[0], env);
  if (arr is! List) return const <Object?>[];
  final varArg = args[1];
  final varName = switch (varArg) {
    OpenUiRefNode(:final name) => name,
    OpenUiStrNode(:final value) => value,
    _ => null,
  };
  if (varName == null || varName.isEmpty) return const <Object?>[];
  final template = args[2];
  final cap = math.min(arr.length, env.limits.maxEachItems);
  final out = <Object?>[];
  for (var i = 0; i < cap; i++) {
    final item = arr[i];
    final substituted = _substituteLoopRef(template, varName, item);
    final childEnv = env.withChild(resolveRef: (refName) => refName == varName ? item : env.resolveRef(refName));
    var res = evaluateOpenUiAst(substituted, childEnv, withSchemaAwareness: withSchemaAwareness);
    if (withSchemaAwareness && res is OpenUiElement) {
      res = _evaluateElementInline(res, childEnv);
    }
    out.add(res);
  }
  return out;
}

OpenUiElement _evaluateElementInline(OpenUiElement el, OpenUiEvalEnv env) {
  if (!el.hasDynamicProps) return el;
  final compDef = env.library?.components[el.typeName];
  final bindableByName = <String, bool>{
    if (compDef != null)
      for (final p in compDef.params) p.name: p.bindable,
  };
  final evaluated = <String, Object?>{};
  for (final entry in el.props.entries) {
    evaluated[entry.key] = _evaluatePropCore(
      entry.value,
      env,
      isBindable: bindableByName[entry.key] ?? false,
      recurseElement: (child) => _evaluateElementInline(child, env),
    );
  }
  return el.copyWith(props: evaluated);
}

Object? _evaluatePropCore(
  Object? value,
  OpenUiEvalEnv env, {
  required bool isBindable,
  required OpenUiElement Function(OpenUiElement) recurseElement,
}) {
  if (value == null || value is String || value is num || value is bool) return value;

  if (value is OpenUiReactiveAssign) {
    return isBindable ? value : env.getState(value.target);
  }

  if (value is OpenUiAst) {
    if (value is OpenUiStateRefNode && isBindable) {
      return OpenUiReactiveAssign(target: value.name, expr: const OpenUiStateRefNode(r'$value'));
    }
    final res = evaluateOpenUiAst(value, env, withSchemaAwareness: true);
    if (res is OpenUiElement) return recurseElement(res);
    if (res is List) {
      return [for (final item in res) item is OpenUiElement ? recurseElement(item) : item];
    }
    if (res is OpenUiReactiveAssign && !isBindable) {
      return env.getState(res.target);
    }
    return res;
  }

  if (value is List) {
    return [
      for (final item in value) _evaluatePropCore(item, env, isBindable: isBindable, recurseElement: recurseElement),
    ];
  }

  if (value is OpenUiElement) return recurseElement(value);
  if (value is OpenUiActionPlan) return value;

  if (value is Map) {
    var needsEval = false;
    for (final v in value.values) {
      if (v != null && v is! String && v is! num && v is! bool) {
        needsEval = true;
        break;
      }
    }
    if (!needsEval) return value;
    return <String, Object?>{
      for (final entry in value.entries)
        '${entry.key}': _evaluatePropCore(entry.value, env, isBindable: isBindable, recurseElement: recurseElement),
    };
  }

  return value;
}

/// 求值整個 `OpenUiParseResult` 的根元件樹（含三元運算子等動態 `rootExpression`）。
OpenUiElement? evaluateOpenUiRoot(
  OpenUiParseResult parseResult, {
  required OpenUiStore store,
  required OpenUiCompiledLibrary library,
  Map<String, OpenUiRuntimeFunction> functions = const {},
  Map<String, Map<String, Object?>> actions = const {},
  List<OpenUiError>? runtimeErrors,
  OpenUiLimits limits = OpenUiLimits.strict,
}) {
  late final OpenUiEvalEnv baseEnv;
  baseEnv = OpenUiEvalEnv(
    getState: (name) => store.get(name),
    resolveRef: (name) {
      for (final q in parseResult.queryStatements) {
        if (q.statementId == name) {
          return q.defaultsAst != null ? evaluateOpenUiAst(q.defaultsAst!, baseEnv) : null;
        }
      }
      for (final m in parseResult.mutationStatements) {
        if (m.statementId == name) {
          return const <String, Object?>{'status': 'idle', 'data': null, 'error': null};
        }
      }
      return null;
    },
    library: library,
    functions: functions,
    actions: actions,
    limits: limits,
  );

  OpenUiElement evaluateElementProps(OpenUiElement el) {
    if (!el.hasDynamicProps) return el;
    final compDef = library.components[el.typeName];
    final bindableByName = <String, bool>{
      if (compDef != null)
        for (final p in compDef.params) p.name: p.bindable,
    };
    final evaluated = <String, Object?>{};
    var currentPropKey = '';
    void report(String msg) {
      runtimeErrors?.add(
        OpenUiError(
          source: 'runtime',
          code: 'runtime-error',
          component: el.typeName,
          statementId: el.statementId,
          message: 'Evaluating prop "$currentPropKey" on ${el.typeName} failed: $msg',
          hint: 'Check the expression used for prop "$currentPropKey"',
        ),
      );
    }

    final propEnv = (functions.isNotEmpty || actions.isNotEmpty) ? baseEnv.withChild(reportError: report) : baseEnv;

    for (final entry in el.props.entries) {
      currentPropKey = entry.key;
      try {
        evaluated[currentPropKey] = _evaluatePropCore(
          entry.value,
          propEnv,
          isBindable: bindableByName[currentPropKey] ?? false,
          recurseElement: evaluateElementProps,
        );
      } catch (e) {
        evaluated[currentPropKey] = entry.value;
        report('$e');
      }
    }
    return el.copyWith(props: evaluated);
  }

  if (parseResult.root != null) {
    return evaluateElementProps(parseResult.root!);
  }
  if (parseResult.rootExpression == null) return null;
  final val = evaluateOpenUiAst(parseResult.rootExpression!, baseEnv, withSchemaAwareness: true);
  if (val is OpenUiElement) {
    return evaluateElementProps(val);
  }
  runtimeErrors?.add(
    const OpenUiError(
      source: 'runtime',
      code: 'no-root',
      statementId: 'root',
      message: 'root does not evaluate to a component',
    ),
  );
  return null;
}
