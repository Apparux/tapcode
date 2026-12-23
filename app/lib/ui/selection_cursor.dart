// 直接登記的 RichText 不會像 Text 自動提供文字游標。依現有命中結果補上，避免把清單空白與按鈕也標成可選取。
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

class SelectionCursor extends SingleChildRenderObjectWidget {
  const SelectionCursor({super.key, required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderSelectionCursor();
}

class _TextCursor extends MouseTrackerAnnotation implements HitTestTarget {
  const _TextCursor() : super(cursor: SystemMouseCursors.text);

  @override
  void handleEvent(PointerEvent event, HitTestEntry entry) {}
}

class _RenderSelectionCursor extends RenderProxyBox {
  static const _cursor = _TextCursor();

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final before = result.path.length;
    final hit = super.hitTest(result, position: position);
    if (!hit) return false;
    // 只檢查這次命中的文字，不遍歷元件樹；連結、輸入框與按鈕的既有游標仍排在前面。
    for (final entry in result.path.skip(before)) {
      if (entry is! BoxHitTestEntry) continue;
      final paragraph = entry.target;
      if (paragraph is! RenderParagraph || paragraph.registrar == null) continue;
      final range = paragraph.getWordBoundary(paragraph.getPositionForOffset(entry.localPosition));
      if (!range.isValid || range.isCollapsed) continue;
      final boxes = paragraph.getBoxesForSelection(TextSelection(baseOffset: range.start, extentOffset: range.end));
      if (boxes.any((box) => box.toRect().contains(entry.localPosition))) {
        result.add(HitTestEntry(_cursor));
        break;
      }
    }
    return true;
  }
}
