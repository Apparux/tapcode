// OpenUI Lang 1.0 官方一致性測試套件（`test/fixtures/openui_1_0/` 共 58 項）與「互动式卡片」插件純函式／安全限制測試。
// 一致性測試對照規則取自 thesysdev/openui（MIT License）`spec/fixtures/1.0/README.md`。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/plugins/host.dart' show applyPlugins;
import 'package:tap_code/plugins/ui_cards/card_tree.dart';
import 'package:tap_code/plugins/ui_cards/openui_ast.dart';
import 'package:tap_code/plugins/ui_cards/openui_eval.dart';
import 'package:tap_code/plugins/ui_cards/openui_library.dart';
import 'package:tap_code/plugins/ui_cards/openui_parser.dart';
import 'package:tap_code/state/ui_card_draft.dart' show applyUiCardDraftInsert, validateUiCardDraftText;
import 'package:tap_code/ui/markdown.dart' show markdownFindCount;
import 'package:tap_code/ui/markdown_html.dart' show markdownHtml;
import 'package:tap_code/ui/markdown_plugins.dart' show MarkdownPlugins, markdownPlugins;

const String _conformanceDir = 'test/fixtures/openui_1_0';

Map<String, Object?> _summarizeAction(
  OpenUiActionStep step,
  Object? Function(OpenUiAst ast) evalAst,
  Map<String, List<String>> actionParamKeys,
) {
  switch (step.kind) {
    case OpenUiActionStepKind.toAssistant:
      return {
        'action': 'ToAssistant',
        'args': step.hasContext ? <Object?>[step.message, step.context] : <Object?>[step.message],
      };
    case OpenUiActionStepKind.openUrl:
      return {
        'action': 'OpenUrl',
        'args': <Object?>[step.url],
      };
    case OpenUiActionStepKind.setState:
      return {
        'action': 'Set',
        'args': <Object?>[step.target, step.valueAst != null ? evalAst(step.valueAst!) : null],
      };
    case OpenUiActionStepKind.resetState:
      return {'action': 'Reset', 'args': step.targets};
    case OpenUiActionStepKind.runStatement:
      return {
        'action': 'Run',
        'args': <Object?>[step.statementId],
      };
    case OpenUiActionStepKind.custom:
      final name = step.customName ?? '';
      final keys = actionParamKeys[name] ?? step.customParams.keys.toList();
      return {
        'action': name,
        'args': [for (final k in keys) _summarizeValue(step.customParams[k], evalAst, actionParamKeys)],
      };
  }
}

Object? _summarizeValue(Object? v, Object? Function(OpenUiAst ast) evalAst, Map<String, List<String>> actionParamKeys) {
  if (v == null || v is String || v is bool) return v;
  if (v is num) return normalizeOpenUiNum(v);
  if (v is List) {
    return [for (final item in v) _summarizeValue(item, evalAst, actionParamKeys)];
  }
  if (v is OpenUiElement) {
    final props = <String, Object?>{};
    for (final entry in v.props.entries) {
      final sv = _summarizeValue(entry.value, evalAst, actionParamKeys);
      if (sv != null) props[entry.key] = sv;
    }
    return {'type': v.typeName, 'props': props};
  }
  if (v is OpenUiActionPlan) {
    return {
      'actions': [for (final s in v.steps) _summarizeAction(s, evalAst, actionParamKeys)],
    };
  }
  if (v is OpenUiReactiveAssign) {
    return {r'$binding': v.target};
  }
  if (v is Map) {
    return <String, Object?>{
      for (final entry in v.entries) '${entry.key}': _summarizeValue(entry.value, evalAst, actionParamKeys),
    };
  }
  return null;
}

bool _deepEqual(Object? a, Object? b) {
  if (a == null || b == null) return a == b;
  if (a is num && b is num) return a == b;
  if (a is String && b is String) return a == b;
  if (a is bool && b is bool) return a == b;
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepEqual(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final k in a.keys) {
      if (!b.containsKey(k) || !_deepEqual(a[k], b[k])) return false;
    }
    return true;
  }
  return false;
}

bool _claimsMultiset(List<Map<String, Object?>> expected, List<Map<String, Object?>> actual) {
  if (expected.length != actual.length) return false;
  final pool = List<Map<String, Object?>>.of(actual);
  final sorted = List<Map<String, Object?>>.of(expected)..sort((a, b) => b.length.compareTo(a.length));
  for (final want in sorted) {
    final idx = pool.indexWhere((cand) => want.entries.every((e) => _deepEqual(e.value, cand[e.key])));
    if (idx < 0) return false;
    pool.removeAt(idx);
  }
  return true;
}

List<String> _asSortedSet(Object? xs) {
  if (xs is! List) return const [];
  return xs.map((e) => '$e').toSet().toList()..sort();
}

void main() {
  tearDown(() {
    clearOpenUiCardCaches();
    markdownPlugins.value = const MarkdownPlugins();
  });

  group('OpenUI Lang 1.0 官方一致性測試樣本（spec/fixtures/1.0 全部 58 項）', () {
    final rawSpec = jsonDecode(File('$_conformanceDir/library.json').readAsStringSync()) as Map<String, Object?>;
    final compiledLib = compileOpenUiLibrarySpec(rawSpec);
    final schemaMap = (rawSpec['schema']! as Map).cast<String, Object?>();
    final rawFunctions = schemaMap['functions'] is Map
        ? (schemaMap['functions']! as Map).cast<String, Object?>()
        : const <String, Object?>{};
    final rawActions = schemaMap['actions'] is Map
        ? (schemaMap['actions']! as Map).cast<String, Object?>()
        : const <String, Object?>{};

    final runtimeFunctions = <String, OpenUiRuntimeFunction>{
      for (final entry in rawFunctions.entries)
        if (entry.key == 'Upper' && entry.value is Map)
          'Upper': OpenUiRuntimeFunction(
            paramsSchema: ((entry.value! as Map)['params']! as Map).cast<String, Object?>(),
            returnsSchema: (entry.value! as Map)['returns'] is Map
                ? ((entry.value! as Map)['returns']! as Map).cast<String, Object?>()
                : null,
            fn: (args) => '${args['text'] ?? ''}'.toUpperCase(),
          ),
    };

    final customActions = <String, Map<String, Object?>>{
      for (final entry in rawActions.entries)
        if (entry.value is Map) entry.key: (entry.value! as Map).cast<String, Object?>(),
    };

    final actionParamKeys = <String, List<String>>{
      for (final entry in customActions.entries)
        entry.key: entry.value['params'] is Map && (entry.value['params']! as Map)['properties'] is Map
            ? (((entry.value['params']! as Map)['properties']! as Map).keys.map((k) => '$k').toList())
            : const <String>[],
    };

    const conformanceLimits = OpenUiLimits(
      maxSourceBytes: 1024 * 1024,
      maxStatements: 2000,
      maxExpandedNodes: 2000,
      maxDepth: 64,
      maxChildrenPerNode: 500,
      maxEachItems: 2000,
      maxTableRows: 1000,
      maxChartPoints: 2000,
    );

    Map<String, Object?> evaluateCanonical(OpenUiParseResult result, {List<String>? statements}) {
      final store = OpenUiStore()..initialize(result.stateDeclarations);
      late final OpenUiEvalEnv env;
      env = OpenUiEvalEnv(
        getState: (name) => store.get(name),
        resolveRef: (name) {
          for (final q in result.queryStatements) {
            if (q.statementId == name) {
              return q.defaultsAst != null ? evaluateOpenUiAst(q.defaultsAst!, env) : null;
            }
          }
          for (final m in result.mutationStatements) {
            if (m.statementId == name) {
              return const <String, Object?>{'status': 'idle', 'data': null, 'error': null};
            }
          }
          return null;
        },
        library: compiledLib,
        functions: runtimeFunctions,
        actions: customActions,
        limits: conformanceLimits,
      );

      final runtimeErrors = <OpenUiError>[];
      final tree = evaluateOpenUiRoot(
        result,
        store: store,
        library: compiledLib,
        functions: runtimeFunctions,
        actions: customActions,
        runtimeErrors: runtimeErrors,
        limits: conformanceLimits,
      );

      final allErrors = <Map<String, Object?>>[
        for (final e in result.errors)
          {
            'source': e.source,
            'code': e.code,
            'statementId': e.statementId,
            if (e.component != null) 'component': e.component,
            if (e.path != null) 'path': e.path,
          },
        for (final e in runtimeErrors)
          {
            'source': e.source,
            'code': e.code,
            'statementId': e.statementId,
            if (e.component != null) 'component': e.component,
            if (e.path != null) 'path': e.path,
          },
      ];

      return {
        '_tree': tree,
        'root': _summarizeValue(tree, (ast) => evaluateOpenUiAst(ast, env), actionParamKeys),
        'errors': [
          for (final e in allErrors) <String, Object?>{'code': e['code'], 'statementId': e['statementId']},
        ],
        'errorObjects': allErrors,
        'unresolved': result.unresolved,
        'orphans': result.orphaned,
        'incomplete': result.incomplete,
        'state': result.stateDeclarations,
        'statements': ?statements,
      };
    }

    List<String> checkExpected(
      String id,
      Map<String, Object?> expected,
      OpenUiParseResult result, {
      List<String>? statements,
    }) {
      final actual = evaluateCanonical(result, statements: statements);
      final diffs = <String>[];

      if (!_deepEqual(expected['root'], actual['root'])) {
        diffs.add('root: expected ${jsonEncode(expected['root'])}, got ${jsonEncode(actual['root'])}');
      }
      final wantErrors = (expected['errors'] as List? ?? const [])
          .map((e) => (e as Map).cast<String, Object?>())
          .toList();
      final gotErrors = actual['errors']! as List<Map<String, Object?>>;
      if (!_claimsMultiset(wantErrors, gotErrors)) {
        diffs.add('errors: expected ${jsonEncode(wantErrors)}, got ${jsonEncode(gotErrors)}');
      }
      if (!_deepEqual(_asSortedSet(expected['unresolved']), _asSortedSet(actual['unresolved']))) {
        diffs.add('unresolved: expected ${expected['unresolved']}, got ${actual['unresolved']}');
      }
      if (!_deepEqual(_asSortedSet(expected['orphans']), _asSortedSet(actual['orphans']))) {
        diffs.add('orphans: expected ${expected['orphans']}, got ${actual['orphans']}');
      }
      if (expected['incomplete'] != actual['incomplete']) {
        diffs.add('incomplete: expected ${expected['incomplete']}, got ${actual['incomplete']}');
      }
      if (expected.containsKey('state') && !_deepEqual(expected['state'], actual['state'])) {
        diffs.add('state: expected ${jsonEncode(expected['state'])}, got ${jsonEncode(actual['state'])}');
      }
      if (expected.containsKey('statements') && !_deepEqual(expected['statements'], actual['statements'])) {
        diffs.add('statements: expected ${expected['statements']}, got ${actual['statements']}');
      }
      if (expected.containsKey('errorObjects')) {
        final wantObjs = (expected['errorObjects']! as List).map((e) => (e as Map).cast<String, Object?>()).toList();
        final gotObjs = actual['errorObjects']! as List<Map<String, Object?>>;
        if (!_claimsMultiset(wantObjs, gotObjs)) {
          diffs.add('errorObjects: expected ${jsonEncode(wantObjs)}, got ${jsonEncode(gotObjs)}');
        }
      }
      if (id.contains('-roundtrip-') && actual['_tree'] is OpenUiElement) {
        final serialized = serializeOpenUiTree(actual['_tree']! as OpenUiElement, compiledLib);
        final reparsed = evaluateCanonical(parseOpenUi(serialized, compiledLib, limits: conformanceLimits))['root'];
        if (!_deepEqual(reparsed, expected['root'])) {
          diffs.add('roundtrip: "$serialized" reparsed to ${jsonEncode(reparsed)}');
        }
      }
      return diffs;
    }

    final rootDir = Directory(_conformanceDir);
    final areas =
        rootDir
            .listSync()
            .whereType<Directory>()
            .map((d) => d.uri.pathSegments.where((s) => s.isNotEmpty).last)
            .toList()
          ..sort();

    // 記錄帶有 Level 2 `interactions.json` 的案例清單，明確核對數量與不執行原因（不默默略過）。
    final interactionOnlySkippedLevel2 = <String>[];

    for (final area in areas) {
      final cases =
          Directory('$_conformanceDir/$area')
              .listSync()
              .whereType<Directory>()
              .map((d) => d.uri.pathSegments.where((s) => s.isNotEmpty).last)
              .toList()
            ..sort();

      for (final caseName in cases) {
        final id = '$area/$caseName';
        final dirPath = '$_conformanceDir/$id';
        final hasInteractions = File('$dirPath/interactions.json').existsSync();
        if (hasInteractions) {
          interactionOnlySkippedLevel2.add(id);
        }

        test('Level 1 程式解析與求值：$id', () {
          final validationFile = File('$dirPath/validation.json');
          if (validationFile.existsSync()) {
            final data = jsonDecode(validationFile.readAsStringSync()) as Map<String, Object?>;
            final list = data['cases']! as List;
            for (var i = 0; i < list.length; i++) {
              final item = (list[i] as Map).cast<String, Object?>();
              final err = validateOpenUiRules(item['value'], item['rules']);
              expect(
                err == null,
                item['valid'],
                reason: 'case #$i rules=${jsonEncode(item['rules'])} value=${jsonEncode(item['value'])} got err=$err',
              );
            }
            return;
          }

          final expected = jsonDecode(File('$dirPath/expected.json').readAsStringSync()) as Map<String, Object?>;
          final chunksFile = File('$dirPath/chunks.json');
          if (chunksFile.existsSync()) {
            final chunks = (jsonDecode(chunksFile.readAsStringSync()) as List).cast<String>();
            final sp = OpenUiStreamingParser(compiledLib, limits: conformanceLimits);
            for (var i = 0; i < chunks.length; i++) {
              sp.push(chunks[i], complete: i == chunks.length - 1);
            }
            final streamedDiffs = checkExpected(id, expected, sp.getResult(complete: true));
            final batchDiffs = checkExpected(
              id,
              expected,
              parseOpenUi(chunks.join(), compiledLib, limits: conformanceLimits),
            );
            expect(streamedDiffs, isEmpty, reason: 'streamed diffs: ${streamedDiffs.join('; ')}');
            expect(batchDiffs, isEmpty, reason: 'batch diffs: ${batchDiffs.join('; ')}');
            return;
          }

          final inputText = File('$dirPath/input.oui').readAsStringSync();
          final patchFile = File('$dirPath/patch.oui');
          if (!patchFile.existsSync()) {
            final diffs = checkExpected(id, expected, parseOpenUi(inputText, compiledLib, limits: conformanceLimits));
            expect(diffs, isEmpty, reason: diffs.join('\n'));
            return;
          }

          final merged = mergeOpenUiStatements(inputText, patchFile.readAsStringSync());
          final stmtHeadRe = RegExp(r'^(\$?\w+)\s*=(?!=)');
          final stmts = <String>[
            for (final line in merged.split('\n'))
              if (stmtHeadRe.firstMatch(line) case final m?) m.group(1)!,
          ];
          final diffs = checkExpected(
            id,
            expected,
            parseOpenUi(merged, compiledLib, limits: conformanceLimits),
            statements: stmts,
          );
          expect(diffs, isEmpty, reason: diffs.join('\n'));
        });
      }
    }

    test('Level 2 interactions.json（共 12 項）均已完成 Level 1 解析求值，且按安全規範不執行外部工具、表單與網址動作', () {
      // 這 12 項的 Level 1（input.oui → expected.json）已在上方全部通過；
      // Level 2（interactions.json）測試宿主執行 Form/Input 輸入提交、Query/Mutation 遠端工具呼叫、
      // @OpenUrl 與自訂 @CopyToClipboard 宿主事件，依本插件安全邊界明確禁止執行。
      expect(interactionOnlySkippedLevel2, const [
        'actions/001-several-actions',
        'actions/002-one-action',
        'actions/003-event-context-any-value',
        'actions/004-event-form-state-per-action',
        'actions/006-query-rerun-on-state',
        'actions/007-mutation-run',
        'actions/008-tool-not-found-stops-plan',
        'actions/009-custom-action',
        'actions/010-one-action-by-reference',
        'state/002-binding-two-way',
        'state/003-form-scope',
        'state/004-form-page-level',
      ]);
    });
  });

  group('官方元件庫映射、安全邊界與五組標準場景樣本', () {
    test('五組標準場景樣本（三方案對比、建置摘要、八月趨勢、未支援與串流、步驟與響應式切換）均可正常解析', () {
      for (final file in const [
        'plans_compare.oui',
        'build_summary.oui',
        'monthly_metrics.oui',
        'unsupported_and_partial.oui',
        'steps_and_sections.oui',
      ]) {
        final src = File('test/fixtures/ui_cards/$file').readAsStringSync();
        final res = parseOpenUiCardOnce(src, streaming: file == 'unsupported_and_partial.oui');
        expect(res, isA<UiCardDocument>(), reason: '$file 應成功解析為 UiCardDocument');
      }
    });

    test('拒絕 ]]>openui: 宿主標記行；現有圖表畫不出的 PieChart 與分組多系列 BarChart 自動轉為表格', () {
      final markerRes = parseOpenUiCardOnce(']]>openui:content\nroot = Card([TextContent("你好")])\n]]>openui:end');
      expect(markerRes, isA<UiCardFailure>());
      expect((markerRes as UiCardFailure).reason, contains(']]>openui:'));

      final chartFallback = parseOpenUiCardOnce('''
root = Card([pie, grouped])
pie = PieChart(["桌面", "手机"], [60, 40], "donut")
grouped = BarChart(["Q1", "Q2"], [Series("A", [10, 20]), Series("B", [15, 25])], "grouped")
''');
      expect(chartFallback, isA<UiCardDocument>());
      final box = (chartFallback as UiCardDocument).root as UiCardBoxNode;
      expect(box.children[0], isA<UiCardTableNode>());
      expect(box.children[1], isA<UiCardTableNode>());
      final pieTable = box.children[0] as UiCardTableNode;
      expect(pieTable.headers, const ['项目', '数值', '占比']);
      expect(pieTable.rows, const [
        ['桌面', '60', '60%'],
        ['手机', '40', '40%'],
      ]);
    });

    test('資源上限（256 KB、400 條語句、12 層嵌套、200 行表格、400 個圖表點、菱形 DAG 展開）與壞資料安全回退', () {
      final huge = 'root = Card([TextContent("${'x' * (260 * 1024)}")])';
      expect(parseOpenUiCardOnce(huge), isA<UiCardFailure>());

      final manyStmts = StringBuffer('root = Card([t0])\n');
      for (var i = 0; i < 405; i++) {
        manyStmts.writeln('t$i = TextContent("$i")');
      }
      expect(parseOpenUiCardOnce(manyStmts.toString()), isA<UiCardFailure>());

      // 14 層深度超過 12 層上限
      final deep = StringBuffer('root = c0\n');
      for (var i = 0; i < 14; i++) {
        deep.writeln('c$i = Card([c${i + 1}])');
      }
      deep.writeln('c14 = TextContent("end")');
      expect(parseOpenUiCardOnce(deep.toString()), isA<UiCardFailure>());

      // 表格超過 200 行
      final rows205 = List<String>.generate(205, (i) => '"r$i"').join(', ');
      expect(parseOpenUiCardOnce('root = Card([Table([Col("A", [$rows205])])])'), isA<UiCardFailure>());

      // 圖表超過 400 個數據點
      final labels210 = List<String>.generate(210, (i) => '"$i"').join(', ');
      final vals210 = List<String>.generate(210, (i) => '$i').join(', ');
      expect(
        parseOpenUiCardOnce(
          'root = Card([LineChart([$labels210], [Series("S1", [$vals210]), Series("S2", [$vals210])])])',
        ),
        isA<UiCardFailure>(),
      );

      // 菱形 DAG 指數展開攔截（僅 12 條語句但展開為 2^10 = 1024 個節點）
      final dag = StringBuffer('root = d0\n');
      for (var i = 0; i < 10; i++) {
        dag.writeln('d$i = Stack([d${i + 1}, d${i + 1}])');
      }
      dag.writeln('d10 = TextContent("leaf")');
      expect(parseOpenUiCardOnce(dag.toString()), isA<UiCardFailure>());
    });

    test('動作過濾與草稿規則：拒絕命令開頭與超長文字，@OpenUrl／@Run／自訂動作不產生按鈕；草稿替換與換行追加正確', () {
      expect(validateUiCardDraftText('/clear'), isNull);
      expect(validateUiCardDraftText('  !rm -rf'), isNull);
      expect(validateUiCardDraftText('\t#heading'), isNull);
      expect(validateUiCardDraftText('   '), isNull);
      expect(validateUiCardDraftText('a' * 2001), isNull);
      expect(validateUiCardDraftText('采用方案一：SQLite FTS5'), '采用方案一：SQLite FTS5');

      final res = parseOpenUiCardOnce('''
q = Query("fetch", {}, { rows: [] })
m = Mutation("save", {})
root = Card([b1, b2, b3, b4, b5])
b1 = Button("外部网址", @OpenUrl("https://example.com"))
b2 = Button("执行变更", Action([@Run(m), @ToAssistant("已保存")]))
b3 = Button("斜线命令", @ToAssistant("/model opus"))
b4 = Button("合法建议", @ToAssistant("请展开说明缓存失效的边界条件"))
b5 = Button("无参默认按钮")
''');
      final box = (res as UiCardDocument).root as UiCardBoxNode;
      expect(box.children.length, 2);
      expect((box.children[0] as UiCardButtonsNode).buttons.single.label, '合法建议');
      expect((box.children[1] as UiCardButtonsNode).buttons.single.label, '无参默认按钮');

      // 草稿未改動可替換，手動改過後換行附加
      final first = applyUiCardDraftInsert(currentDraft: '', insertText: '采用方案一');
      expect(first.nextText, '采用方案一');
      final second = applyUiCardDraftInsert(
        currentDraft: first.nextText,
        insertText: '采用方案二',
        trackedPrefix: first.trackedPrefix,
        trackedInserted: first.trackedInserted,
      );
      expect(second.nextText, '采用方案二');
      final afterManualEdit = applyUiCardDraftInsert(
        currentDraft: '我已有手写补充：采用方案二',
        insertText: '采用方案三',
        trackedPrefix: second.trackedPrefix,
        trackedInserted: second.trackedInserted,
      );
      expect(afterManualEdit.nextText, '我已有手写补充：采用方案二\n采用方案三');
    });

    test('插件開關影響搜尋計數與 HTML 匯出：啟用時只搜可見文字，停用時按普通程式碼區塊計數，匯出保留圍欄原文', () {
      const md = '''
正文说明。

```openui-lang
root = Card([CardHeader("检索方案对比"), TextContent("内置虚拟表毫秒级响应")])
```
''';
      // 預設未啟用插件：搜尋會命中程式碼原文中的 `CardHeader`（markdownFindCount 接收已正規化的 foldText 關鍵字）
      applyPlugins((_) => false);
      expect(markdownFindCount(md, 'cardheader'), 1);

      // 啟用 ui-cards 插件：只搜卡片可見文字，不命中內部元件名 `CardHeader`
      applyPlugins((id) => id == 'ui-cards');
      expect(markdownFindCount(md, 'cardheader'), 0);
      expect(markdownFindCount(md, '检索方案对比'), 1);
      expect(markdownFindCount(md, '毫秒级响应'), 1);

      // HTML 匯出保留 openui-lang 原始碼
      final html = markdownHtml(md);
      expect(html, contains('language-openui-lang'));
      expect(html, contains('检索方案对比'));
    });
  });
}
