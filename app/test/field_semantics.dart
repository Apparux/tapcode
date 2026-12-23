// 文字欄位逐字輸入時在讀屏樹裡的位置。網頁版開啟讀屏時照讀屏樹排列 DOM：輸入欄的節點換了上一層、同層原有節點的
// 先後改變，或任何一層祖先的角色改變（引擎會換一個新元素再把子節點搬過去），正在編輯的元素都會被移開再插回，瀏覽器
// 隨即讓它失焦；手機上鍵盤可能就此收起。
import 'dart:ui' show SemanticsFlags;

import 'package:flutter/semantics.dart' show DebugSemanticsDumpOrder, SemanticsNode;
import 'package:flutter_test/flutter_test.dart';

/// 先聚焦 [editable]（`EditableText` 的 Finder），再逐一輸入 [texts]，每次都檢查輸入欄的讀屏節點、上一層、同層原有節點的
/// 先後與各層祖先的標記都不變。不比對祖先的名稱：名稱改變不會讓引擎換元素。
Future<void> expectFieldStaysPut(WidgetTester tester, Finder editable, List<String> texts) async {
  ({int id, int parent, List<int> siblings, List<(int, bool, bool, SemanticsFlags)> ancestors}) place() {
    final node = tester.getSemantics(editable);
    final parent = node.parent!;
    return (
      id: node.id,
      parent: parent.id,
      siblings: [for (final n in parent.debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder)) n.id],
      // SemanticsFlags 有相等比較但沒有可讀的 toString：另列按鈕與文字欄位兩個標記，失敗時看得出是哪一層變了角色。
      ancestors: [
        for (SemanticsNode? n = parent; n != null; n = n.parent)
          (n.id, n.flagsCollection.isButton, n.flagsCollection.isTextField, n.flagsCollection),
      ],
    );
  }

  await tester.showKeyboard(editable);
  await tester.pump();
  var last = place();
  for (final text in texts) {
    await tester.enterText(editable, text);
    await tester.pump();
    final now = place();
    expect(now.id, last.id, reason: '輸入「$text」後輸入欄換了讀屏節點');
    expect(now.parent, last.parent, reason: '輸入「$text」後輸入欄換了上一層');
    expect(
      [
        for (final id in now.siblings)
          if (last.siblings.contains(id)) id,
      ],
      [
        for (final id in last.siblings)
          if (now.siblings.contains(id)) id,
      ],
      reason: '輸入「$text」後同一層原有節點的先後改變',
    );
    expect(now.ancestors, last.ancestors, reason: '輸入「$text」後上層節點的角色改變');
    last = now;
  }
}
