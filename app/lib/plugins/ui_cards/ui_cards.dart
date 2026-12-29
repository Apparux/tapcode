// 「互动式卡片」預設插件（`plugins/default/ui-cards/`）的 Dart 版入口：
// 將 `openui` 與 `openui-lang` 圍欄區塊經 OpenUI Lang 1.0 解析求值後轉為中間元件樹，交由輕量卡片視圖渲染。
import 'package:flutter/widgets.dart';

import '../../state/ui_card_draft.dart';
import '../../ui/find.dart' show FindBlockScope;
import '../../ui/markdown.dart' show BlockFenceScope;
import 'card_tree.dart';
import 'openui_library.dart';
import 'ui_cards_view.dart';

export 'card_tree.dart' show UiCardDocument, UiCardFailure, UiCardNode, UiCardPending, UiCardRenderResult;
export 'openui_library.dart' show clearOpenUiCardCaches, openUiCardSearchText, parseOpenUiCardOnce, tapOpenUiLibrary;

/// `MarkdownPlugins.blocks['openui']` 與 `MarkdownPlugins.blocks['openui-lang']` 的建構入口。
Widget uiCardBlock(String source, {required bool dark, required double size}) =>
    _OpenUiCardBlock(source: source, baseSize: size);

class _OpenUiCardBlock extends StatelessWidget {
  const _OpenUiCardBlock({required this.source, required this.baseSize});

  final String source;
  final double baseSize;

  String _resolveSlotKey(BuildContext context) {
    final blockKey = FindBlockScope.of(context);
    final fenceIdx = BlockFenceScope.indexOf(context);
    if (blockKey != null && blockKey.isNotEmpty) return '$blockKey#$fenceIdx';
    final prefix = source.length <= 48 ? source : source.substring(0, 48);
    return 'adhoc#$fenceIdx#${prefix.hashCode}';
  }

  @override
  Widget build(BuildContext context) {
    final fenceUnclosed = BlockFenceScope.unclosedOf(context);
    // 僅當該則回覆仍在輸出（沿用對話頁 MarkdownTableScope.streaming，即 live && last）且圍欄未閉合時視為串流中；
    // 回覆已結束但圍欄未閉合或缺少組件時不再顯示「生成中…」與留位框，改在卡片底部提示內容不完整。
    final streaming = fenceUnclosed && BlockFenceScope.streamingOf(context);
    final slotKey = _resolveSlotKey(context);
    final runtime = openUiCardRuntimeFor(slotKey);
    final draftController = UiCardDraftScope.maybeOf(context)?.controller;

    return UiCardResultView(
      source: source,
      baseSize: baseSize,
      streaming: streaming,
      listenables: [runtime, ?draftController],
      result: () {
        var res = runtime.resolve(source, streaming: streaming, fenceUnclosed: fenceUnclosed);
        // 回覆已結束但尾行語法截斷時，以寬鬆解析挽救已完成的前段元件，並標記為不完整（不畫留位框）。
        if (!streaming && fenceUnclosed && res is UiCardFailure) {
          final lenient = runtime.resolve(source, streaming: true, fenceUnclosed: true, reserveSlotsOverride: false);
          if (lenient is UiCardDocument) {
            res = UiCardDocument(root: lenient.root, skippedTypes: lenient.skippedTypes, incomplete: true);
          }
        }
        return res;
      },
    );
  }
}
