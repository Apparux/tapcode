// 畫在畫面外的一棵元件樹（不顯示、不接觸控）：排版量大小、換內容重排，再畫成一張圖。「复制为图片」用它把卡片畫成
// PNG（網頁端 chatImage.ts 把卡片放在畫面外、交給 modern-screenshot 截圖）。
// 自己的 BuildOwner、PipelineOwner 與 RenderView，跟畫面上的元件樹分開；寬度固定、高度照內容。用完要 dispose。
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

class Offscreen {
  Offscreen({required this.width}) {
    final dispatcher = WidgetsBinding.instance.platformDispatcher;
    _view = RenderView(
      view: dispatcher.implicitView ?? dispatcher.views.first,
      configuration: ViewConfiguration(
        logicalConstraints: BoxConstraints(minWidth: width, maxWidth: width),
        devicePixelRatio: 1,
      ),
      child: RenderPositionedBox(alignment: Alignment.topLeft, child: _boundary),
    );
    _pipeline.rootNode = _view;
    _view.prepareInitialFrame();
  }

  /// 寬度（邏輯像素）；高度照內容。
  final double width;

  final _boundary = RenderRepaintBoundary();
  final _pipeline = PipelineOwner();
  final _build = BuildOwner(focusManager: FocusManager());
  late final RenderView _view;
  RenderObjectToWidgetElement<RenderBox>? _root;

  /// 換上 [child] 並排版，傳回大小。
  Size layout(Widget child) {
    _root = RenderObjectToWidgetAdapter<RenderBox>(
      container: _boundary,
      child: child,
    ).attachToRenderTree(_build, _root);
    _build.buildScope(_root!);
    _build.finalizeTree();
    _pipeline.flushLayout();
    return _boundary.size;
  }

  /// 畫成圖：每個邏輯像素畫成 [pixelRatio] 個像素。
  Future<ui.Image> toImage(double pixelRatio) {
    _pipeline.flushCompositingBits();
    _pipeline.flushPaint();
    return _boundary.toImage(pixelRatio: pixelRatio);
  }

  /// 卸下元件（State 的 dispose 照常跑）、釋放圖層。
  void dispose() {
    final root = _root;
    if (root != null) {
      RenderObjectToWidgetAdapter<RenderBox>(container: _boundary).attachToRenderTree(_build, root);
      _build.buildScope(root);
      _build.finalizeTree();
    }
    _root = null;
    _pipeline.rootNode = null;
    _view.dispose();
    _boundary.dispose();
    _pipeline.dispose();
  }
}
