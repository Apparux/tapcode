// OpenUI 官方元件庫（`openuiChatLibrary`／`openuiLibrary`）參數順序定義、求值會話快取與中間元件樹轉換器。
// 元件名稱與位置參數順序對齊 thesysdev/openui `packages/react-ui/src/genui-lib/`（MIT License），
// 將求值後的 `OpenUiElement` 映射為與格式無關的 `UiCardNode`（`card_tree.dart`）。

import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../state/ui_card_draft.dart' show validateUiCardDraftText;
import 'card_tree.dart';
import 'openui_ast.dart';
import 'openui_eval.dart';
import 'openui_parser.dart';

OpenUiParamDef _p(
  String name, {
  bool required = false,
  bool bindable = false,
  Object? defaultValue,
  bool hasDefault = false,
}) => OpenUiParamDef(
  name: name,
  required: required,
  bindable: bindable,
  hasDefault: hasDefault,
  defaultValue: defaultValue,
);

OpenUiComponentDef _comp(String name, List<OpenUiParamDef> params) => OpenUiComponentDef(name: name, params: params);

/// 明確標為第一版不支援的官方元件（識別其位置參數以便略過並註明型別，容器類保留其內部可渲染子元件）。
const Set<String> unsupportedOpenUiComponentNames = {
  // 表單與輸入類
  'Form',
  'FormControl',
  'Label',
  'Input',
  'TextArea',
  'Select',
  'SelectItem',
  'DatePicker',
  'Slider',
  'CheckBoxGroup',
  'CheckBoxItem',
  'RadioGroup',
  'RadioItem',
  'SwitchGroup',
  'SwitchItem',
  'Chips',
  'ChipItem',
  'OptionCards',
  'OptionCard',
  // 圖片與視覺卡類
  'Image',
  'ImageBlock',
  'ImageGallery',
  'ImageText',
  'ImageTextLarge',
  'VisualCardBlock',
  'VisualCardItem',
  // 彈窗、輪播與可編輯表格
  'Modal',
  'Carousel',
  'EditableTable',
  // 其他未納入第一版的圖表與圖示按鈕
  'Icon',
  'IconButton',
  'IconText',
  'AreaChart',
  'RadarChart',
  'RadialChart',
  'ScatterChart',
  'ScatterSeries',
  'Point',
  'MarkDownRenderer',
  'EntityList',
  'SnippetCardBlock',
  'SnippetCardItem',
  'OverviewCardBlock',
  'OverviewCardItem',
  'ContextCardBlock',
  'ContextCardItem',
  'CompositeCardBlock',
  'CompositeCardItem',
};

/// 官方 `openuiChatLibrary` 與 `openuiLibrary` 聯集的位置參數規格。
final OpenUiCompiledLibrary tapOpenUiLibrary = OpenUiCompiledLibrary(
  rootNames: const ['Card', 'Stack'],
  calls: Map<String, OpenUiCallDef>.unmodifiable(openUiBuiltinCalls),
  components: {
    // ── 排版 ──
    'Card': _comp('Card', [
      _p('children', required: true),
      _p('variantOrSources'),
      _p('direction'),
      _p('gap'),
      _p('align'),
      _p('justify'),
      _p('wrap'),
    ]),
    'CardHeader': _comp('CardHeader', [_p('title'), _p('subtitle')]),
    'Stack': _comp('Stack', [
      _p('children', required: true),
      _p('direction'),
      _p('gap'),
      _p('align'),
      _p('justify'),
      _p('wrap'),
    ]),
    'SectionBlock': _comp('SectionBlock', [_p('sections', required: true), _p('isFoldable')]),
    'SectionItem': _comp('SectionItem', [
      _p('value', required: true),
      _p('trigger', required: true),
      _p('content', required: true),
    ]),
    'Separator': _comp('Separator', [_p('orientation'), _p('decorative')]),

    // ── 文字與清單 ──
    'Text': _comp('Text', [
      _p('variant', hasDefault: true, defaultValue: 'text'),
      _p('value'),
      _p('subtext'),
      _p('subtextVariant', hasDefault: true, defaultValue: 'text'),
      _p('size', hasDefault: true, defaultValue: 'sm'),
    ]),
    'BoldText': _comp('BoldText', [
      _p('variant', hasDefault: true, defaultValue: 'text'),
      _p('value'),
      _p('subtext'),
      _p('subtextVariant', hasDefault: true, defaultValue: 'text'),
      _p('size', hasDefault: true, defaultValue: 'sm'),
    ]),
    'TextContent': _comp('TextContent', [_p('text', required: true), _p('size')]),
    'InlineHeader': _comp('InlineHeader', [_p('heading', required: true), _p('description')]),
    'Callout': _comp('Callout', [
      _p('variant', required: true),
      _p('title', required: true),
      _p('description', required: true),
      _p('visible', bindable: true),
    ]),
    'TextCallout': _comp('TextCallout', [_p('variant'), _p('title'), _p('description')]),
    'Tag': _comp('Tag', [_p('text', required: true), _p('icon'), _p('size'), _p('variant')]),
    'TagBlock': _comp('TagBlock', [_p('tags', required: true), _p('size')]),
    'CodeBlock': _comp('CodeBlock', [_p('language', required: true), _p('codeString', required: true)]),
    'ListBlock': _comp('ListBlock', [_p('items', required: true), _p('variant'), _p('size')]),
    'ListItem': _comp('ListItem', [
      _p('title', required: true),
      _p('subtitle'),
      _p('image'),
      _p('actionLabel'),
      _p('action'),
    ]),
    'Steps': _comp('Steps', [_p('items', required: true)]),
    'StepsItem': _comp('StepsItem', [_p('title', required: true), _p('details', required: true)]),

    // ── 資料與圖表 ──
    'Table': _comp('Table', [_p('columns', required: true)]),
    'Col': _comp('Col', [_p('label', required: true), _p('data'), _p('type')]),
    'MetricIndicatorInline': _comp('MetricIndicatorInline', [_p('value', required: true), _p('subtext'), _p('trend')]),
    'MetricIndicatorWithStrikethrough': _comp('MetricIndicatorWithStrikethrough', [
      _p('value', required: true),
      _p('subtext'),
      _p('previousValue'),
      _p('trend'),
    ]),
    'MetricIndicator': _comp('MetricIndicator', [_p('value', required: true), _p('subtext'), _p('trend')]),
    'BarChart': _comp('BarChart', [
      _p('labels', required: true),
      _p('series', required: true),
      _p('variant'),
      _p('xLabel'),
      _p('yLabel'),
      _p('height'),
      _p('stackGroups'),
    ]),
    'HorizontalBarChart': _comp('HorizontalBarChart', [
      _p('labels', required: true),
      _p('series', required: true),
      _p('variant'),
      _p('xLabel'),
      _p('yLabel'),
    ]),
    'LineChart': _comp('LineChart', [
      _p('labels', required: true),
      _p('series', required: true),
      _p('variant'),
      _p('xLabel'),
      _p('yLabel'),
      _p('height'),
    ]),
    'PieChart': _comp('PieChart', [
      _p('labels', required: true),
      _p('values', required: true),
      _p('variant'),
      _p('appearance'),
    ]),
    'SingleStackedBarChart': _comp('SingleStackedBarChart', [
      _p('labels', required: true),
      _p('values', required: true),
    ]),
    'Series': _comp('Series', [_p('category', required: true), _p('values', required: true)]),
    'Slice': _comp('Slice', [_p('category', required: true), _p('value', required: true)]),

    // ── 收合 ──
    'Tabs': _comp('Tabs', [_p('items', required: true)]),
    'TabItem': _comp('TabItem', [
      _p('value', required: true),
      _p('trigger', required: true),
      _p('content', required: true),
    ]),
    'Accordion': _comp('Accordion', [_p('items', required: true)]),
    'AccordionItem': _comp('AccordionItem', [
      _p('value', required: true),
      _p('trigger', required: true),
      _p('content', required: true),
    ]),

    // ── 選擇與追問 ──
    'Button': _comp('Button', [_p('label', required: true), _p('action'), _p('variant'), _p('type'), _p('size')]),
    'Buttons': _comp('Buttons', [_p('buttons', required: true), _p('direction')]),
    'FollowUpBlock': _comp('FollowUpBlock', [_p('items', required: true)]),
    'FollowUpItem': _comp('FollowUpItem', [_p('text', required: true)]),

    // ── 明確不支援的官方元件（登記參數名以辨識並拆出可顯示的子節點）──
    'Modal': _comp('Modal', [_p('title'), _p('open', bindable: true), _p('children'), _p('size')]),
    'Carousel': _comp('Carousel', [_p('children'), _p('variant')]),
    'EditableTable': _comp('EditableTable', [_p('name'), _p('columns'), _p('data')]),
    'DatePicker': _comp('DatePicker', [
      _p('name'),
      _p('mode'),
      _p('placeholder'),
      _p('rules'),
      _p('value', bindable: true),
    ]),
    'Form': _comp('Form', [_p('name'), _p('buttons'), _p('fields')]),
    'FormControl': _comp('FormControl', [_p('label'), _p('input'), _p('hint')]),
    'Label': _comp('Label', [_p('text'), _p('htmlFor')]),
    'Input': _comp('Input', [_p('name'), _p('placeholder'), _p('type'), _p('rules'), _p('value', bindable: true)]),
    'TextArea': _comp('TextArea', [
      _p('name'),
      _p('placeholder'),
      _p('rows'),
      _p('rules'),
      _p('value', bindable: true),
    ]),
    'Select': _comp('Select', [_p('name'), _p('items'), _p('placeholder'), _p('rules'), _p('value', bindable: true)]),
    'SelectItem': _comp('SelectItem', [_p('value'), _p('label')]),
    'Slider': _comp('Slider', [
      _p('name'),
      _p('variant'),
      _p('min'),
      _p('max'),
      _p('step'),
      _p('defaultValue'),
      _p('rules'),
      _p('value', bindable: true),
    ]),
    'CheckBoxGroup': _comp('CheckBoxGroup', [_p('name'), _p('items'), _p('rules'), _p('value', bindable: true)]),
    'CheckBoxItem': _comp('CheckBoxItem', [_p('label'), _p('description'), _p('name'), _p('defaultChecked')]),
    'RadioGroup': _comp('RadioGroup', [
      _p('name'),
      _p('items'),
      _p('defaultValue'),
      _p('rules'),
      _p('value', bindable: true),
    ]),
    'RadioItem': _comp('RadioItem', [_p('label'), _p('description'), _p('value')]),
    'SwitchGroup': _comp('SwitchGroup', [_p('name'), _p('items'), _p('variant'), _p('value', bindable: true)]),
    'SwitchItem': _comp('SwitchItem', [_p('label'), _p('description'), _p('name'), _p('defaultChecked')]),
    'Chips': _comp('Chips', [_p('name'), _p('mode'), _p('items'), _p('rules'), _p('value', bindable: true)]),
    'ChipItem': _comp('ChipItem', [_p('value'), _p('label'), _p('icon')]),
    'OptionCards': _comp('OptionCards', [
      _p('name'),
      _p('mode'),
      _p('items'),
      _p('rules'),
      _p('value', bindable: true),
    ]),
    'OptionCard': _comp('OptionCard', [_p('value'), _p('title'), _p('subtitle'), _p('media')]),
    'Image': _comp('Image', [_p('src'), _p('alt')]),
    'ImageBlock': _comp('ImageBlock', [_p('src'), _p('alt'), _p('caption')]),
    'ImageGallery': _comp('ImageGallery', [_p('images')]),
    'ImageText': _comp('ImageText', [_p('image'), _p('title'), _p('subtitle')]),
    'ImageTextLarge': _comp('ImageTextLarge', [_p('image'), _p('title'), _p('subtitle')]),
    'VisualCardBlock': _comp('VisualCardBlock', [_p('items'), _p('layout'), _p('responsive'), _p('action'), _p('gap')]),
    'VisualCardItem': _comp('VisualCardItem', [_p('id'), _p('image'), _p('body'), _p('tag')]),
    'Icon': _comp('Icon', [_p('name'), _p('category')]),
    'IconButton': _comp('IconButton', [_p('icon'), _p('action'), _p('variant'), _p('size')]),
    'IconText': _comp('IconText', [
      _p('icon'),
      _p('iconVariant'),
      _p('iconSize'),
      _p('title'),
      _p('subtitle'),
      _p('bold'),
      _p('layout'),
    ]),
    'AreaChart': _comp('AreaChart', [
      _p('labels'),
      _p('series'),
      _p('variant'),
      _p('xLabel'),
      _p('yLabel'),
      _p('height'),
    ]),
    'RadarChart': _comp('RadarChart', [_p('labels'), _p('series')]),
    'RadialChart': _comp('RadialChart', [_p('labels'), _p('values')]),
    'ScatterChart': _comp('ScatterChart', [_p('datasets'), _p('xLabel'), _p('yLabel')]),
    'ScatterSeries': _comp('ScatterSeries', [_p('name'), _p('points')]),
    'Point': _comp('Point', [_p('x'), _p('y'), _p('z')]),
    'MarkDownRenderer': _comp('MarkDownRenderer', [_p('textMarkdown'), _p('variant')]),
    'EntityList': _comp('EntityList', [_p('rows'), _p('size'), _p('header'), _p('footer')]),
    'SnippetCardBlock': _comp('SnippetCardBlock', [
      _p('items'),
      _p('layout'),
      _p('responsive'),
      _p('action'),
      _p('gap'),
    ]),
    'SnippetCardItem': _comp('SnippetCardItem', [_p('id'), _p('lhs'), _p('rhs')]),
    'OverviewCardBlock': _comp('OverviewCardBlock', [
      _p('items'),
      _p('layout'),
      _p('responsive'),
      _p('action'),
      _p('gap'),
    ]),
    'OverviewCardItem': _comp('OverviewCardItem', [_p('id'), _p('top'), _p('bottom')]),
    'ContextCardBlock': _comp('ContextCardBlock', [
      _p('items'),
      _p('layout'),
      _p('responsive'),
      _p('action'),
      _p('gap'),
    ]),
    'ContextCardItem': _comp('ContextCardItem', [
      _p('id'),
      _p('title'),
      _p('body'),
      _p('bgColor'),
      _p('bgImageSrc'),
      _p('bgImageAlt'),
    ]),
    'CompositeCardBlock': _comp('CompositeCardBlock', [
      _p('items'),
      _p('layout'),
      _p('responsive'),
      _p('action'),
      _p('gap'),
    ]),
    'CompositeCardItem': _comp('CompositeCardItem', [_p('id'), _p('header'), _p('body'), _p('footer')]),
  },
);

final RegExp _openUiHostMarkerRe = RegExp(r'^\s*\]\]>openui:', multiLine: true);

/// 單張卡片的解析與響應式狀態執行期會話：
/// - 串流期間使用 `OpenUiStreamingParser` 增量解析；
/// - 保留卡片內的 `$variable` 狀態（`@Set`／`@Reset` 修改後立即通知重繪，且不被後續串流區塊覆寫）。
class OpenUiCardRuntime extends ChangeNotifier {
  OpenUiCardRuntime({this.limits = OpenUiLimits.strict})
    : _streamParser = OpenUiStreamingParser(tapOpenUiLibrary, extractFences: false, limits: limits);

  final OpenUiLimits limits;
  final OpenUiStreamingParser _streamParser;
  final OpenUiStore _store = OpenUiStore();

  String? _lastSource;
  bool? _lastStreaming;
  bool? _lastFenceUnclosed;
  bool? _lastReserveOverride;
  int _stateVersion = 0;
  int _cachedVersion = -1;
  OpenUiParseResult? _lastParseResult;
  UiCardRenderResult? _cachedRenderResult;

  UiCardRenderResult resolve(
    String source, {
    required bool streaming,
    bool fenceUnclosed = false,
    bool? reserveSlotsOverride,
  }) {
    if (_lastSource == source &&
        _lastStreaming == streaming &&
        _lastFenceUnclosed == fenceUnclosed &&
        _lastReserveOverride == reserveSlotsOverride &&
        _cachedVersion == _stateVersion &&
        _cachedRenderResult != null) {
      return _cachedRenderResult!;
    }

    _lastSource = source;
    _lastStreaming = streaming;
    _lastFenceUnclosed = fenceUnclosed;
    _lastReserveOverride = reserveSlotsOverride;

    // 嚴格拒絕 `]]>openui:` 宿主標記行。
    if (_openUiHostMarkerRe.hasMatch(source)) {
      _cachedVersion = _stateVersion;
      _cachedRenderResult = const UiCardFailure('不支持 ]]>openui: 标记行，请在围栏内直接书写 OpenUI 语句');
      return _cachedRenderResult!;
    }

    final parseResult = streaming
        ? _streamParser.setText(source, complete: false)
        : () {
            // 若先前已經由串流累積到同一前綴，直接以 complete: true 收尾即可，不必從頭重算已完成陳述式。
            final res = _streamParser.setText(source, complete: true);
            return res;
          }();
    _lastParseResult = parseResult;

    if (parseResult.exceededLimit != null) {
      _cachedVersion = _stateVersion;
      _cachedRenderResult = UiCardFailure(parseResult.exceededLimit!);
      return _cachedRenderResult!;
    }

    _store.initialize(parseResult.stateDeclarations);

    final result = _compileRenderResult(
      parseResult,
      streaming: streaming,
      fenceUnclosed: fenceUnclosed,
      reserveSlotsOverride: reserveSlotsOverride,
    );
    _cachedVersion = _stateVersion;
    _cachedRenderResult = result;
    return result;
  }

  void _applyStateSteps(List<OpenUiActionStep> steps) {
    final pr = _lastParseResult;
    if (pr == null) return;
    late final OpenUiEvalEnv env;
    env = OpenUiEvalEnv(
      getState: (name) => _store.get(name),
      resolveRef: (name) {
        for (final q in pr.queryStatements) {
          if (q.statementId == name) {
            return q.defaultsAst != null ? evaluateOpenUiAst(q.defaultsAst!, env) : null;
          }
        }
        for (final m in pr.mutationStatements) {
          if (m.statementId == name) {
            return const <String, Object?>{'status': 'idle', 'data': null, 'error': null};
          }
        }
        return null;
      },
      library: tapOpenUiLibrary,
      limits: limits,
    );

    var mutated = false;
    for (final step in steps) {
      if (step.kind == OpenUiActionStepKind.setState && step.target != null && step.valueAst != null) {
        final nextVal = evaluateOpenUiAst(step.valueAst!, env);
        _store.set(step.target!, nextVal);
        mutated = true;
      } else if (step.kind == OpenUiActionStepKind.resetState && step.targets.isNotEmpty) {
        _store.reset(step.targets);
        mutated = true;
      }
    }
    if (mutated) {
      _stateVersion++;
      notifyListeners();
    }
  }

  UiCardRenderResult _compileRenderResult(
    OpenUiParseResult parseResult, {
    required bool streaming,
    bool fenceUnclosed = false,
    bool? reserveSlotsOverride,
  }) {
    if (parseResult.statementCount == 0) {
      return streaming ? const UiCardPending() : const UiCardFailure('未识别到有效的 OpenUI 语句');
    }

    final runtimeErrors = <OpenUiError>[];
    final evaluatedRoot = evaluateOpenUiRoot(
      parseResult,
      store: _store,
      library: tapOpenUiLibrary,
      runtimeErrors: runtimeErrors,
      limits: limits,
    );

    if (evaluatedRoot == null) {
      if (streaming) return const UiCardPending();
      return const UiCardFailure('缺少根组件（需定义 root 或顶层 Card／Stack）');
    }

    final skipped = <String>[];
    void addSkipped(String name) {
      if (name.isNotEmpty && !skipped.contains(name)) skipped.add(name);
    }

    for (final err in parseResult.errors) {
      if (err.code == 'unknown-component' && err.component != null) {
        addSkipped(err.component!);
      }
    }

    // 僅在仍在串流輸出（streaming 為 true）時保留未到達槽位的虛線留位；已結束的訊息不畫留位，只標記 incomplete 供底部提示。
    final reserveSlots = reserveSlotsOverride ?? (streaming && parseResult.unresolved.isNotEmpty);
    final isIncomplete = streaming || parseResult.incomplete || parseResult.unresolved.isNotEmpty || fenceUnclosed;
    String? limitError;
    final mapper = _OpenUiTreeMapper(
      limits: limits,
      unresolvedCount: parseResult.unresolved.length,
      reserveUnresolvedSlots: reserveSlots,
      onSkipType: addSkipped,
      onLimitExceeded: (msg) => limitError ??= msg,
      onRunStateSteps: _applyStateSteps,
    );

    final rootNodes = mapper.mapElement(evaluatedRoot, 'root', depth: 0);
    if (limitError != null) {
      return UiCardFailure(limitError!);
    }
    if (rootNodes.isEmpty) {
      return streaming
          ? const UiCardPending()
          : UiCardDocument(
              root: const UiCardBoxNode(id: 'root', children: []),
              skippedTypes: skipped,
              incomplete: isIncomplete,
            );
    }

    final rootNode = rootNodes.length == 1 ? rootNodes.first : UiCardStackNode(id: 'root', children: rootNodes);

    return UiCardDocument(root: rootNode, skippedTypes: skipped, incomplete: isIncomplete);
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 全域 LRU 會話快取与無狀態快速解析（搜尋計數用）
// ─────────────────────────────────────────────────────────────────────────────

const int _maxRuntimeSessions = 256;
final LinkedHashMap<String, OpenUiCardRuntime> _runtimeCache = LinkedHashMap();

OpenUiCardRuntime openUiCardRuntimeFor(String cardSlotKey) {
  final existing = _runtimeCache.remove(cardSlotKey);
  if (existing != null) {
    _runtimeCache[cardSlotKey] = existing;
    return existing;
  }
  if (_runtimeCache.length >= _maxRuntimeSessions) {
    _runtimeCache.remove(_runtimeCache.keys.first)?.dispose();
  }
  final created = OpenUiCardRuntime();
  _runtimeCache[cardSlotKey] = created;
  return created;
}

/// 單次解析並傳回渲染結果（供單元測試與對話內搜尋文字擷取使用）。
UiCardRenderResult parseOpenUiCardOnce(
  String source, {
  bool streaming = false,
  OpenUiLimits limits = OpenUiLimits.strict,
}) {
  final runtime = OpenUiCardRuntime(limits: limits);
  return runtime.resolve(source, streaming: streaming);
}

/// 擷取 `openui`／`openui-lang` 圍欄的可見純文字（供對話內搜尋計數使用；失敗時退回源碼原文）。
String openUiCardSearchText(String source) {
  final res = parseOpenUiCardOnce(source, streaming: false);
  return switch (res) {
    UiCardDocument(:final root) => collectUiCardVisibleText(root),
    _ => source,
  };
}

/// 清空卡片解析與互動狀態快取（供測試隔離使用）。
void clearOpenUiCardCaches() {
  for (final r in _runtimeCache.values) {
    r.dispose();
  }
  _runtimeCache.clear();
  clearUiCardViewStateCache();
}

// ─────────────────────────────────────────────────────────────────────────────
// `OpenUiElement` → `UiCardNode` 映射器
// ─────────────────────────────────────────────────────────────────────────────

class _OpenUiTreeMapper {
  _OpenUiTreeMapper({
    required this.limits,
    required this.unresolvedCount,
    required this.reserveUnresolvedSlots,
    required this.onSkipType,
    required this.onLimitExceeded,
    required this.onRunStateSteps,
  });

  final OpenUiLimits limits;
  final int unresolvedCount;
  final bool reserveUnresolvedSlots;
  final void Function(String typeName) onSkipType;
  final void Function(String reason) onLimitExceeded;
  final void Function(List<OpenUiActionStep> steps) onRunStateSteps;

  int _nodeCount = 0;

  int _pendingSlotsOf(OpenUiElement el) => (reserveUnresolvedSlots && unresolvedCount > 0) ? el.pendingChildren : 0;

  List<UiCardNode> mapAny(Object? raw, String fallbackId, {required int depth}) {
    if (raw == null) return const [];
    if (raw is OpenUiElement) return mapElement(raw, fallbackId, depth: depth);
    if (raw is String) {
      return raw.isEmpty ? const [] : [UiCardTextNode(id: fallbackId, text: raw)];
    }
    if (raw is num || raw is bool) {
      return [UiCardTextNode(id: fallbackId, text: openUiValueToString(raw))];
    }
    if (raw is List) {
      final out = <UiCardNode>[];
      for (var i = 0; i < raw.length; i++) {
        out.addAll(mapAny(raw[i], '$fallbackId.$i', depth: depth));
      }
      return out;
    }
    return const [];
  }

  List<UiCardNode> _mapChildList(Object? rawList, String parentId, {required int depth}) {
    if (rawList is! List) return mapAny(rawList, '$parentId.0', depth: depth + 1);
    if (rawList.length > limits.maxChildrenPerNode) {
      onLimitExceeded('单层子组件超过 ${limits.maxChildrenPerNode} 个上限');
      return const [];
    }
    final out = <UiCardNode>[];
    for (var i = 0; i < rawList.length; i++) {
      out.addAll(mapAny(rawList[i], '$parentId.$i', depth: depth + 1));
    }
    return out;
  }

  List<UiCardNode> mapElement(OpenUiElement el, String fallbackId, {required int depth}) {
    if (depth > limits.maxDepth) {
      onLimitExceeded('卡片嵌套超过 ${limits.maxDepth} 层上限');
      return const [];
    }
    _nodeCount++;
    if (_nodeCount > limits.maxExpandedNodes) {
      onLimitExceeded('展开节点超过 ${limits.maxExpandedNodes} 个上限');
      return const [];
    }

    final id = el.statementId ?? el.componentId ?? fallbackId;
    final p = el.props;

    // 第一版明確不支援的官方元件：記錄型別並保留容器內可渲染的子元件。
    if (unsupportedOpenUiComponentNames.contains(el.typeName)) {
      onSkipType(el.typeName);
      if (el.typeName == 'Modal') {
        return _mapChildList(p['children'], id, depth: depth);
      }
      if (el.typeName == 'Carousel') {
        final slides = p['children'];
        if (slides is List) {
          final out = <UiCardNode>[];
          for (var i = 0; i < slides.length; i++) {
            out.addAll(_mapChildList(slides[i], '$id.s$i', depth: depth));
          }
          return out;
        }
      }
      return const [];
    }

    switch (el.typeName) {
      case 'Card':
        final variantRaw = p['variantOrSources'];
        final variant = switch (variantRaw) {
          'sunk' => UiCardSurfaceVariant.sunk,
          'clear' => UiCardSurfaceVariant.clear,
          _ => UiCardSurfaceVariant.card,
        };
        final children = _mapChildList(p['children'], id, depth: depth);
        return [
          UiCardBoxNode(
            id: id,
            variant: variant,
            direction: p['direction'] == 'row' ? Axis.horizontal : Axis.vertical,
            gap: _parseGap(p['gap']),
            align: _parseAlign(p['align']),
            wrap: p['wrap'] == true,
            children: children,
            pendingSlots: _pendingSlotsOf(el),
          ),
        ];

      case 'CardHeader':
        final title = _optStr(p['title']);
        final subtitle = _optStr(p['subtitle']);
        if (title == null && subtitle == null) return const [];
        return [UiCardHeaderNode(id: id, title: title, subtitle: subtitle)];

      case 'Stack':
        final children = _mapChildList(p['children'], id, depth: depth);
        return [
          UiCardStackNode(
            id: id,
            direction: p['direction'] == 'row' ? Axis.horizontal : Axis.vertical,
            gap: _parseGap(p['gap']),
            align: _parseAlign(p['align']),
            wrap: p['wrap'] == true,
            children: children,
            pendingSlots: _pendingSlotsOf(el),
          ),
        ];

      case 'SectionBlock':
        final rawSections = p['sections'];
        final entries = <UiCardSectionEntry>[];
        if (rawSections is List) {
          for (var i = 0; i < rawSections.length; i++) {
            final item = rawSections[i];
            if (item is OpenUiElement && item.typeName == 'SectionItem') {
              final val = _str(item.props['value'], fallback: 'sec-$i');
              final trigger = _str(item.props['trigger']);
              final content = _mapChildList(item.props['content'], '$id.$val', depth: depth + 1);
              entries.add(UiCardSectionEntry(value: val, title: trigger, children: content));
            }
          }
        }
        if (entries.isEmpty) return const [];
        return [UiCardSectionBlockNode(id: id, sections: entries, foldable: p['isFoldable'] != false)];

      case 'Separator':
        return [UiCardSeparatorNode(id: id, vertical: p['orientation'] == 'vertical')];

      case 'TextContent':
        final text = _str(p['text']);
        final sizeRaw = _optStr(p['size']) ?? 'default';
        final (size, bold) = switch (sizeRaw) {
          'small' => (UiCardTextSize.small, false),
          'small-heavy' => (UiCardTextSize.small, true),
          'large' => (UiCardTextSize.large, false),
          'large-heavy' => (UiCardTextSize.large, true),
          _ => (UiCardTextSize.normal, false),
        };
        return [UiCardTextNode(id: id, text: text, size: size, bold: bold)];

      case 'Text':
      case 'BoldText':
        final isBold = el.typeName == 'BoldText';
        final rawVariant = p['variant'];
        final rawValue = p['value'];
        // 相容單參數 `Text("內容")` 與標準雙參數 `Text("number", "$48,200", "+8.1%", "metric", "md")`。
        final bool singleArgStyle =
            rawValue == null && rawVariant is String && rawVariant != 'text' && rawVariant != 'number';
        final variant = singleArgStyle ? 'text' : _str(rawVariant, fallback: 'text');
        final value = singleArgStyle ? rawVariant : _str(rawValue);
        final subtext = _optStr(p['subtext']);
        final subVariant = _str(p['subtextVariant'], fallback: 'text');
        final sizeToken = _str(p['size'], fallback: 'sm');
        final size = switch (sizeToken) {
          'xs' => UiCardTextSize.xs,
          'sm' => UiCardTextSize.small,
          'lg' => UiCardTextSize.large,
          _ => UiCardTextSize.normal,
        };
        // 指標增減方向不代表好壞（例如延遲下降為改善），預設一律使用中性色。
        const subTone = UiCardTone.neutral;
        final _ = subVariant;
        return [
          UiCardTextNode(
            id: id,
            text: value,
            subtext: subtext,
            size: size,
            bold: isBold,
            tabular: variant == 'number',
            subtextTone: subTone,
          ),
        ];

      case 'InlineHeader':
        return [UiCardInlineHeaderNode(id: id, heading: _str(p['heading']), description: _optStr(p['description']))];

      case 'Callout':
        if (p['visible'] == false) return const [];
        return [
          UiCardCalloutNode(
            id: id,
            tone: _parseTone(p['variant'], fallback: UiCardTone.info),
            title: _optStr(p['title']),
            description: _optStr(p['description']),
          ),
        ];

      case 'TextCallout':
        final title = _optStr(p['title']);
        final desc = _optStr(p['description']);
        if (title == null && desc == null) return const [];
        return [
          UiCardCalloutNode(
            id: id,
            tone: _parseTone(p['variant'], fallback: UiCardTone.neutral),
            title: title,
            description: desc,
          ),
        ];

      case 'Tag':
        final text = _str(p['text']);
        if (text.isEmpty) return const [];
        return [
          UiCardTagsNode(
            id: id,
            tags: [
              UiCardTagEntry(
                text: text,
                tone: _parseTone(p['variant'], fallback: UiCardTone.neutral),
                large: p['size'] == 'lg',
              ),
            ],
          ),
        ];

      case 'TagBlock':
        final rawTags = p['tags'];
        if (rawTags is! List) return const [];
        final large = p['size'] == 'lg';
        final entries = <UiCardTagEntry>[];
        for (final item in rawTags) {
          if (item is OpenUiElement && item.typeName == 'Tag') {
            final t = _str(item.props['text']);
            if (t.isNotEmpty) {
              entries.add(
                UiCardTagEntry(
                  text: t,
                  tone: _parseTone(item.props['variant'], fallback: UiCardTone.neutral),
                  large: item.props['size'] == 'lg' || large,
                ),
              );
            }
          } else {
            final t = _str(item);
            if (t.isNotEmpty) entries.add(UiCardTagEntry(text: t, large: large));
          }
        }
        return entries.isEmpty ? const [] : [UiCardTagsNode(id: id, tags: entries)];

      case 'CodeBlock':
        return [UiCardCodeBlockNode(id: id, language: _str(p['language']), code: _str(p['codeString']))];

      case 'ListBlock':
        final rawItems = p['items'];
        if (rawItems is! List) return const [];
        final entries = <UiCardListEntry>[];
        for (final item in rawItems) {
          if (item is OpenUiElement && item.typeName == 'ListItem') {
            final title = _str(item.props['title']);
            final subtitle = _optStr(item.props['subtitle']);
            final actionLabel = _optStr(item.props['actionLabel']);
            final rawAction = item.props['action'];
            final action = rawAction != null ? _convertAction(rawAction, defaultLabel: title) : null;
            entries.add(UiCardListEntry(title: title, subtitle: subtitle, actionLabel: actionLabel, action: action));
          }
        }
        if (entries.isEmpty) return const [];
        return [
          UiCardListBlockNode(id: id, items: entries, numbered: p['variant'] != 'image', compact: p['size'] == 'small'),
        ];

      case 'Steps':
        final rawItems = p['items'];
        if (rawItems is! List) return const [];
        final steps = <UiCardStepEntry>[];
        for (final item in rawItems) {
          if (item is OpenUiElement && item.typeName == 'StepsItem') {
            steps.add(UiCardStepEntry(title: _str(item.props['title']), details: _str(item.props['details'])));
          }
        }
        return steps.isEmpty ? const [] : [UiCardStepsNode(id: id, items: steps)];

      case 'Table':
        return _mapTable(id, p['columns']);

      case 'MetricIndicatorInline':
      case 'MetricIndicatorWithStrikethrough':
      case 'MetricIndicator':
        final val = _str(p['value']);
        final subtext = _optStr(p['subtext']);
        final prev = el.typeName == 'MetricIndicatorWithStrikethrough' ? _optStr(p['previousValue']) : null;
        final (trendText, trendTone) = _parseTrend(p['trend']);
        return [
          UiCardMetricNode(
            id: id,
            value: val,
            subtext: subtext,
            previousValue: prev,
            trendText: trendText,
            trendTone: trendTone,
            inlineLayout: el.typeName != 'MetricIndicatorWithStrikethrough',
          ),
        ];

      case 'BarChart':
        return _mapBarChart(id, p);

      case 'HorizontalBarChart':
        return _mapHorizontalBarChart(id, p);

      case 'LineChart':
        return _mapLineChart(id, p);

      case 'PieChart':
        return _mapPieOr1DTable(id, p['labels'], p['values'], asStackedBarIfCompact: false);

      case 'SingleStackedBarChart':
        return _mapPieOr1DTable(id, p['labels'], p['values'], asStackedBarIfCompact: true);

      case 'Tabs':
        final rawItems = p['items'];
        if (rawItems is! List) return const [];
        final tabs = <UiCardTabEntry>[];
        for (var i = 0; i < rawItems.length; i++) {
          final item = rawItems[i];
          if (item is OpenUiElement && item.typeName == 'TabItem') {
            final val = _str(item.props['value'], fallback: 'tab-$i');
            final label = _str(item.props['trigger'], fallback: val);
            final children = _mapChildList(item.props['content'], '$id.$val', depth: depth + 1);
            tabs.add(UiCardTabEntry(value: val, label: label, children: children));
          }
        }
        return tabs.isEmpty ? const [] : [UiCardTabsNode(id: id, tabs: tabs)];

      case 'Accordion':
        final rawItems = p['items'];
        if (rawItems is! List) return const [];
        final items = <UiCardAccordionEntry>[];
        for (var i = 0; i < rawItems.length; i++) {
          final item = rawItems[i];
          if (item is OpenUiElement && item.typeName == 'AccordionItem') {
            final val = _str(item.props['value'], fallback: 'acc-$i');
            final title = _str(item.props['trigger'], fallback: val);
            final children = _mapChildList(item.props['content'], '$id.$val', depth: depth + 1);
            items.add(UiCardAccordionEntry(value: val, title: title, children: children));
          }
        }
        return items.isEmpty ? const [] : [UiCardAccordionNode(id: id, items: items)];

      case 'Button':
        final item = _mapButtonItem(el, id);
        return item == null
            ? const []
            : [
                UiCardButtonsNode(id: id, buttons: [item]),
              ];

      case 'Buttons':
        final rawBtns = p['buttons'];
        if (rawBtns is! List) return const [];
        final items = <UiCardButtonItem>[];
        for (var i = 0; i < rawBtns.length; i++) {
          final b = rawBtns[i];
          if (b is OpenUiElement && b.typeName == 'Button') {
            final mapped = _mapButtonItem(b, '$id.$i');
            if (mapped != null) items.add(mapped);
          }
        }
        if (items.isEmpty) return const [];
        return [
          UiCardButtonsNode(
            id: id,
            buttons: items,
            direction: p['direction'] == 'column' ? Axis.vertical : Axis.horizontal,
          ),
        ];

      case 'FollowUpBlock':
        final rawItems = p['items'];
        if (rawItems is! List) return const [];
        final items = <UiCardButtonItem>[];
        for (var i = 0; i < rawItems.length; i++) {
          final it = rawItems[i];
          final text = (it is OpenUiElement && it.typeName == 'FollowUpItem') ? _str(it.props['text']) : _str(it);
          final safe = validateUiCardDraftText(text);
          if (safe != null) {
            final bid = (it is OpenUiElement ? it.statementId ?? it.componentId : null) ?? '$id.$i';
            items.add(
              UiCardButtonItem(
                id: bid,
                label: safe,
                action: UiCardAction(assistantText: safe),
              ),
            );
          }
        }
        return items.isEmpty ? const [] : [UiCardFollowUpNode(id: id, items: items)];

      default:
        onSkipType(el.typeName);
        return const [];
    }
  }

  UiCardButtonItem? _mapButtonItem(OpenUiElement el, String fallbackId) {
    final id = el.statementId ?? el.componentId ?? fallbackId;
    final label = _str(el.props['label']).trim();
    if (label.isEmpty) return null;
    final rawAction = el.props['action'];
    final action = _convertAction(rawAction, defaultLabel: label, implicitDefault: rawAction == null);
    if (action == null) return null;
    return UiCardButtonItem(id: id, label: label, action: action, destructive: el.props['type'] == 'destructive');
  }

  /// 依安全規則過濾動作：
  /// - 僅允許 `@ToAssistant`（需通過命令前綴與 2000 字上限檢查）、`@Set`、`@Reset`；
  /// - `@OpenUrl`、`@Run`、自訂動作一律不執行；若無任何可執行步驟，傳回 null（對應按鈕不顯示）。
  UiCardAction? _convertAction(Object? rawAction, {required String defaultLabel, bool implicitDefault = false}) {
    if (implicitDefault) {
      final safe = validateUiCardDraftText(defaultLabel);
      return safe == null ? null : UiCardAction(assistantText: safe);
    }
    if (rawAction is! OpenUiActionPlan) return null;
    if (rawAction.steps.isEmpty) return null;

    String? assistantText;
    final stateSteps = <OpenUiActionStep>[];
    for (final step in rawAction.steps) {
      switch (step.kind) {
        case OpenUiActionStepKind.toAssistant:
          final safe = validateUiCardDraftText(step.message);
          if (safe != null) assistantText = safe;
        case OpenUiActionStepKind.setState || OpenUiActionStepKind.resetState:
          stateSteps.add(step);
        case OpenUiActionStepKind.runStatement:
          // Mutation 未執行視同中止後續步驟（spec 6.3）。
          if (step.refKind == OpenUiRuntimeRefKind.mutation) {
            return stateSteps.isEmpty ? null : UiCardAction(onMutateCardState: () => onRunStateSteps(stateSteps));
          }
        case OpenUiActionStepKind.openUrl || OpenUiActionStepKind.custom:
          break;
      }
    }

    if (assistantText == null && stateSteps.isEmpty) return null;
    return UiCardAction(
      assistantText: assistantText,
      onMutateCardState: stateSteps.isEmpty ? null : () => onRunStateSteps(stateSteps),
    );
  }

  List<UiCardNode> _mapTable(String id, Object? rawColumns) {
    if (rawColumns is! List || rawColumns.isEmpty) return const [];
    final headers = <String>[];
    final alignments = <TextAlign?>[];
    final colCells = <List<String>>[];
    var maxRows = 0;

    for (final col in rawColumns) {
      if (col is! OpenUiElement || col.typeName != 'Col') continue;
      headers.add(_str(col.props['label']));
      final colType = _optStr(col.props['type']);
      alignments.add(colType == 'number' ? TextAlign.right : null);
      final data = col.props['data'];
      final cells = <String>[];
      if (data is List) {
        for (final cell in data) {
          cells.add(_cellPlainText(cell));
        }
      } else if (data != null) {
        cells.add(_cellPlainText(data));
      }
      if (cells.length > maxRows) maxRows = cells.length;
      colCells.add(cells);
    }

    if (headers.isEmpty) return const [];
    if (maxRows > limits.maxTableRows) {
      onLimitExceeded('表格超过 ${limits.maxTableRows} 行上限');
      return const [];
    }

    final rows = <List<String>>[];
    for (var r = 0; r < maxRows; r++) {
      rows.add([for (var c = 0; c < headers.length; c++) r < colCells[c].length ? colCells[c][r] : '']);
    }
    return [UiCardTableNode(id: id, headers: headers, alignments: alignments, rows: rows)];
  }

  String _cellPlainText(Object? cell) {
    if (cell == null) return '';
    if (cell is OpenUiElement) {
      return switch (cell.typeName) {
        'Tag' || 'TextContent' => _str(cell.props['text']),
        'Text' || 'BoldText' => _str(cell.props['value'] ?? cell.props['variant']),
        'Button' => _str(cell.props['label']),
        'MetricIndicatorInline' || 'MetricIndicatorWithStrikethrough' || 'MetricIndicator' => _str(cell.props['value']),
        _ => '',
      };
    }
    return openUiValueToString(cell);
  }

  (List<String>, List<UiCardChartSeries>, bool)? _extract2DChartData(Map<String, Object?> p) {
    final rawLabels = p['labels'];
    final rawSeries = p['series'];
    if (rawLabels is! List || rawSeries is! List) return null;
    final labels = [for (final l in rawLabels) _str(l)];
    if (labels.isEmpty) return null;

    final series = <UiCardChartSeries>[];
    var totalPoints = 0;
    var hasNegative = false;
    for (var i = 0; i < rawSeries.length; i++) {
      final item = rawSeries[i];
      String? name;
      List<Object?>? rawVals;
      if (item is OpenUiElement && item.typeName == 'Series') {
        name = _str(item.props['category'], fallback: '系列 ${i + 1}');
        rawVals = item.props['values'] is List ? (item.props['values']! as List).cast<Object?>() : null;
      } else if (item is Map) {
        name = _str(item['category'] ?? item['name'], fallback: '系列 ${i + 1}');
        rawVals = item['values'] is List ? (item['values']! as List).cast<Object?>() : null;
      }
      if (name == null || rawVals == null) continue;
      final values = <double?>[];
      for (var b = 0; b < labels.length; b++) {
        final v = b < rawVals.length ? rawVals[b] : null;
        if (v == null) {
          values.add(null);
        } else {
          final d = openUiToNumber(v).toDouble();
          if (d < 0) hasNegative = true;
          values.add(d);
        }
      }
      totalPoints += values.length;
      series.add(UiCardChartSeries(name: name, values: values));
    }

    if (series.isEmpty) return null;
    if (totalPoints > limits.maxChartPoints || labels.length > limits.maxTableRows) {
      if (totalPoints > limits.maxChartPoints) {
        onLimitExceeded('图表数据点超过 ${limits.maxChartPoints} 个上限');
        return null;
      }
    }
    return (labels, series, hasNegative);
  }

  UiCardTableNode _chart2DAsTable(
    String id,
    List<String> labels,
    List<UiCardChartSeries> series, {
    String? xLabel,
    String? yLabel,
  }) {
    final headers = <String>[(xLabel != null && xLabel.isNotEmpty) ? xLabel : '项目', for (final s in series) s.name];
    final alignments = <TextAlign?>[null, for (var i = 0; i < series.length; i++) TextAlign.right];
    final rowCap = math.min(labels.length, limits.maxTableRows);
    final rows = <List<String>>[
      for (var r = 0; r < rowCap; r++)
        [
          labels[r],
          for (final s in series) r < s.values.length && s.values[r] != null ? openUiNumToString(s.values[r]!) : '—',
        ],
    ];
    return UiCardTableNode(id: id, caption: yLabel, headers: headers, alignments: alignments, rows: rows);
  }

  List<UiCardNode> _mapBarChart(String id, Map<String, Object?> p) {
    final extracted = _extract2DChartData(p);
    if (extracted == null) return const [];
    final (labels, series, hasNegative) = extracted;
    final stacked = p['variant'] == 'stacked';
    final xLabel = _optStr(p['xLabel']);
    final yLabel = _optStr(p['yLabel']);

    // 內建 BucketColumnChart 支援單系列或 2–4 段非負堆疊柱；分組多系列或含負值改以表格呈現。
    final canDrawColumns = !hasNegative && (series.length == 1 || (stacked && series.length <= 4));
    if (!canDrawColumns) {
      return [_chart2DAsTable(id, labels, series, xLabel: xLabel, yLabel: yLabel)];
    }
    return [
      UiCardColumnChartNode(
        id: id,
        labels: labels,
        series: series,
        stacked: stacked && series.length > 1,
        xLabel: xLabel,
        yLabel: yLabel,
      ),
    ];
  }

  List<UiCardNode> _mapHorizontalBarChart(String id, Map<String, Object?> p) {
    final extracted = _extract2DChartData(p);
    if (extracted == null) return const [];
    final (labels, series, hasNegative) = extracted;
    final xLabel = _optStr(p['xLabel']);
    final yLabel = _optStr(p['yLabel']);

    // 內建 RankedBarList 支援單系列非負橫條；多系列或負值改以表格呈現。
    if (hasNegative || series.length != 1) {
      return [_chart2DAsTable(id, labels, series, xLabel: xLabel, yLabel: yLabel)];
    }
    return [
      UiCardHorizontalBarNode(
        id: id,
        labels: labels,
        values: [for (final v in series.first.values) v ?? 0],
        seriesName: series.first.name,
        xLabel: xLabel,
        yLabel: yLabel,
      ),
    ];
  }

  List<UiCardNode> _mapLineChart(String id, Map<String, Object?> p) {
    final extracted = _extract2DChartData(p);
    if (extracted == null) return const [];
    final (labels, series, hasNegative) = extracted;
    final xLabel = _optStr(p['xLabel']);
    final yLabel = _optStr(p['yLabel']);

    // TrendLineChart 以 0 為下界且需至少 2 個刻度；不足或含負值時改以表格呈現。
    if (hasNegative || labels.length < 2) {
      return [_chart2DAsTable(id, labels, series, xLabel: xLabel, yLabel: yLabel)];
    }
    return [UiCardLineChartNode(id: id, labels: labels, series: series, xLabel: xLabel, yLabel: yLabel)];
  }

  List<UiCardNode> _mapPieOr1DTable(
    String id,
    Object? rawLabels,
    Object? rawValues, {
    required bool asStackedBarIfCompact,
  }) {
    final labels = <String>[];
    final values = <double>[];

    if (rawLabels is List && rawLabels.isNotEmpty && rawLabels.first is OpenUiElement) {
      for (final item in rawLabels) {
        if (item is OpenUiElement && item.typeName == 'Slice') {
          labels.add(_str(item.props['category']));
          values.add(openUiToNumber(item.props['value']).toDouble());
        }
      }
    } else if (rawLabels is List && rawValues is List) {
      final count = math.min(rawLabels.length, rawValues.length);
      for (var i = 0; i < count; i++) {
        labels.add(_str(rawLabels[i]));
        values.add(openUiToNumber(rawValues[i]).toDouble());
      }
    }

    if (labels.isEmpty) return const [];
    if (labels.length > limits.maxTableRows || labels.length > limits.maxChartPoints) {
      onLimitExceeded('图表数据点超过上限');
      return const [];
    }

    final nonNegative = values.every((v) => v >= 0);
    final total = values.fold<double>(0, (a, b) => a + (b > 0 ? b : 0));

    if (asStackedBarIfCompact && nonNegative && total > 0 && labels.length <= 3) {
      return [UiCardStackedMeterNode(id: id, labels: labels, values: values)];
    }

    // 現有圖表組件無圓餅圖／環圈圖，依規範直接以含佔比的表格呈現資料。
    final rows = <List<String>>[
      for (var i = 0; i < labels.length; i++)
        [
          labels[i],
          openUiNumToString(values[i]),
          total > 0 && nonNegative
              ? '${((values[i] / total) * 100).toStringAsFixed(1).replaceFirst(RegExp(r'\.0$'), '')}%'
              : '—',
        ],
    ];
    return [
      UiCardTableNode(
        id: id,
        headers: const ['项目', '数值', '占比'],
        alignments: const [null, TextAlign.right, TextAlign.right],
        rows: rows,
      ),
    ];
  }
}

String _str(Object? v, {String fallback = ''}) {
  if (v == null) return fallback;
  return openUiValueToString(v);
}

String? _optStr(Object? v) {
  if (v == null) return null;
  final s = openUiValueToString(v).trim();
  return s.isEmpty ? null : s;
}

UiCardGap _parseGap(Object? raw) => switch (raw) {
  'none' => UiCardGap.none,
  'xs' => UiCardGap.xs,
  's' => UiCardGap.sm,
  'l' => UiCardGap.lg,
  'xl' || '2xl' => UiCardGap.xl,
  _ => UiCardGap.md,
};

UiCardAlign _parseAlign(Object? raw) => switch (raw) {
  'start' => UiCardAlign.start,
  'center' => UiCardAlign.center,
  'end' => UiCardAlign.end,
  _ => UiCardAlign.stretch,
};

UiCardTone _parseTone(Object? raw, {required UiCardTone fallback}) => switch (raw) {
  'neutral' || 'gray' => UiCardTone.neutral,
  'info' || 'blue' => UiCardTone.info,
  'success' || 'green' => UiCardTone.success,
  'warning' || 'amber' => UiCardTone.warning,
  'danger' || 'error' || 'red' => UiCardTone.danger,
  _ => fallback,
};

(String?, UiCardTone) _parseTrend(Object? raw) {
  if (raw is! Map) return (null, UiCardTone.neutral);
  final dir = raw['direction'];
  final val = raw['value'];
  if (val == null) return (null, UiCardTone.neutral);
  final numStr = openUiNumToString(openUiToNumber(val).abs());
  // 升降方向不推斷好壞（如延遲 -18% 為改善），預設一律中性色；僅在原文顯式指定語意時才著色。
  final explicitTone = switch (raw['sentiment'] ?? raw['tone'] ?? raw['variant']) {
    'success' || 'positive' || 'good' => UiCardTone.success,
    'danger' || 'error' || 'negative' || 'bad' => UiCardTone.danger,
    'warning' || 'amber' => UiCardTone.warning,
    _ => UiCardTone.neutral,
  };
  if (dir == 'up') return ('+$numStr%', explicitTone);
  if (dir == 'down') return ('-$numStr%', explicitTone);
  return ('$numStr%', explicitTone);
}
