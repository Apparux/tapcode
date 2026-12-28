// 表格的操作：排序、圖表、複製（Markdown、CSV）與整頁檢視。資料與判讀在 logic/table_data.dart，表格本身的排法在
// markdown.dart 的 [_TableView]，這裡只在外面加操作：
// - 只有外面包了 [MarkdownTableScope]（對話的回覆、檔案預覽）、資料列滿 [tableToolsMinRows]、已經輸出完的表格才有；其他
//   表格照原樣畫，元件樹一層都不多。
// - 滑鼠操作：平常跟沒有操作時一模一樣。滑鼠在表格上移動（或鍵盤移到表格）時，右上外側浮出工具列、表頭露出排序的箭頭，都
//   不佔位置。圖表在原位置換掉表格。
// - 觸控：不浮任何按鈕，短按表格推入整頁，在裡面排序、看圖表、複製。
// - 排序與圖表只是看的方式，記在 [MarkdownTableMemory]（這個會話或這份檔案開著的時候），不改內容。
part of 'markdown.dart';

/// 裡面的 Markdown 表格有操作（見檔頭）。[block] 是哪一段內容（一則回覆、一個檔案），[streaming] 是它還在輸出：最後那一張
/// 表格可能還會多幾列，先不提供操作。
class MarkdownTableScope extends InheritedWidget {
  const MarkdownTableScope({
    super.key,
    required this.memory,
    required this.block,
    this.streaming = false,
    required super.child,
  });

  final MarkdownTableMemory memory;
  final String block;
  final bool streaming;

  static MarkdownTableScope? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MarkdownTableScope>();

  @override
  bool updateShouldNotify(MarkdownTableScope old) =>
      old.memory != memory || old.block != block || old.streaming != streaming;
}

/// 記著每一張表格現在怎麼排、在看表格還是圖表：捲出畫面再捲回來不會重設。
class MarkdownTableMemory {
  final _states = <String, _TableState>{};

  _TableState _of(String id) => _states.putIfAbsent(id, _TableState.new);
}

enum _TableMode { table, bar, line }

/// 一張表格看的方式。
class _TableState extends ChangeNotifier {
  String? _header;
  TableSort? _sort;
  var _mode = _TableMode.table;

  /// 圖表畫哪幾欄，最多兩欄；位置決定顏色，拿掉一欄時另一欄的顏色不變。
  final _slots = <int?>[null, null];
  var _latest = 0;

  TableSort? get sort => _sort;

  /// 內容換了（檔案改了欄位、前面插了一張表格）：表頭不同就從頭開始，不把舊的排序套到別的欄上。
  void adopt(String header) {
    if (header == _header) return;
    _header = header;
    _sort = null;
    _mode = _TableMode.table;
    _slots.fillRange(0, 2, null);
    _latest = 0;
  }

  void sortBy(int column) {
    _sort = nextTableSort(_sort, column);
    notifyListeners();
  }

  /// 畫不成圖表時一律是表格。
  _TableMode modeOf(TableData data) => data.chartColumns.isEmpty ? _TableMode.table : _mode;

  void show(_TableMode mode) {
    if (mode == _mode) return;
    _mode = mode;
    notifyListeners();
  }

  /// 「图表」先畫哪一種：名稱像時間序列、又還照原本的順序時是折線，其他是長條。
  void showChart(TableData data) =>
      show(data.timeline && (_sort == null || _sort!.column == data.labelColumn) ? _TableMode.line : _TableMode.bar);

  /// 畫哪幾欄，照表格裡的先後。
  List<({int column, int slot})> picks(TableData data) {
    final picked = [
      for (final (slot, column) in _slots.indexed)
        if (column != null && data.chartColumns.contains(column)) (column: column, slot: slot),
    ]..sort((a, b) => a.column - b.column);
    return picked.isEmpty ? [(column: data.chartColumns.first, slot: 0)] : picked;
  }

  /// 選或取消一欄：至少留一欄；已經有兩欄時換掉比較早選的那一欄。
  void pick(int column, TableData data) {
    final picked = picks(data);
    _slots.fillRange(0, 2, null);
    for (final each in picked) {
      _slots[each.slot] = each.column;
    }
    final at = _slots.indexOf(column);
    if (at >= 0) {
      if (picked.length < 2) return;
      _slots[at] = null;
      _latest = 1 - at;
    } else {
      final free = _slots.indexOf(null);
      final slot = free >= 0 ? free : 1 - _latest;
      _slots[slot] = column;
      _latest = slot;
    }
    notifyListeners();
  }
}

/// 一格的字（排序、判讀與 CSV 用）：換行照換行，圖片寫說明文字，其餘的格式去掉。
String _cellText(md.Element cell) {
  final out = StringBuffer();
  void walk(md.Node node) {
    if (node is md.Text) out.write(node.text);
    if (node is! md.Element) return;
    if (node.tag == 'br') return out.write('\n');
    if (node.tag == 'img') return out.write(node.attributes['alt'] ?? '');
    node.children?.forEach(walk);
  }

  cell.children?.forEach(walk);
  return out.toString().trim();
}

/// 表格節點的每一列（第一列是表頭）。
Iterable<List<md.Element>> _tableCells(md.Element table) sync* {
  for (final section in table.children!.cast<md.Element>()) {
    for (final row in section.children!.cast<md.Element>()) {
      yield row.children!.cast<md.Element>().toList();
    }
  }
}

/// 有操作的一張表格。
class _TableTools extends StatefulWidget {
  const _TableTools({
    super.key,
    required this.node,
    required this.style,
    required this.builder,
    required this.rows,
    required this.source,
    required this.state,
    required this.found,
  });

  final md.Element node;
  final _Style style;

  /// 畫這一段內容的那一個（整頁照它再畫一份）。
  final _Builder builder;
  final List<List<_Cell>> rows;

  /// 表格的原文。
  final String source;
  final _TableState state;

  /// 對話內搜尋有符合處在這張表格裡：一律畫成表格，跳過來才看得到。
  final bool found;

  @override
  State<_TableTools> createState() => _TableToolsState();
}

class _TableToolsState extends State<_TableTools> {
  /// 表頭的字；其他每一格的字第一次用到（移上去、排序、打開整頁）才讀，捲過去的表格不花這個時間。
  late List<String> _headers = _readHeaders();
  TableData? _read;
  TableData get _data => _read ??= TableData(_headers, [
    for (final row in _tableCells(widget.node).skip(1)) [for (final cell in row) _cellText(cell)],
  ]);

  List<String> _readHeaders() => [for (final cell in _tableCells(widget.node).first) _cellText(cell)];

  final _portal = FloatPortalController(debugLabel: 'table-tools');
  final _table = TapFocusNode(debugLabel: 'table');
  final _segment = TapFocusNode(debugLabel: 'table-mode');

  /// 工具列開著：表頭的箭頭跟著露出來，也才用 Tab 移得到。
  final _shown = ValueNotifier(false);
  Timer? _leaving;
  ScrollPosition? _scroll;

  /// 指標在表格上、在工具列上；工具列的選單開著或正顯示「已复制」；用鍵盤移到裡面。
  var _over = false;
  var _onTools = false;
  var _held = false;
  var _keyed = false;

  /// 工具列排在右側外面（一排圖示），不在右上方：上面那一塊有字，或表格的頂端已經捲出畫面。
  var _beside = false;

  /// 看得到的範圍（捲動區在 Overlay 裡的位置）。
  Rect? _view;

  @override
  void initState() {
    super.initState();
    widget.state.adopt(_headerLine);
  }

  @override
  void didUpdateWidget(_TableTools old) {
    super.didUpdateWidget(old);
    if (!identical(old.node, widget.node)) {
      _headers = _readHeaders();
      _read = null;
    }
    widget.state.adopt(_headerLine);
  }

  @override
  void dispose() {
    _leaving?.cancel();
    _scroll?.removeListener(_scrolled);
    _table.dispose();
    _segment.dispose();
    _shown.dispose();
    super.dispose();
  }

  String get _headerLine => widget.source.substring(0, widget.source.indexOf('\n'));

  double get _px => UiScale.touchOf(context) ? 1.0 : desktopPx;

  // ---- 工具列的出現與收起 ----

  void _hover(PointerHoverEvent event) {
    // 只認滑鼠真的移動：捲動時表格從停著的指標底下經過，不閃出工具列。
    if (event.kind == PointerDeviceKind.touch) return;
    _over = true;
    _open();
  }

  void _open() {
    _leaving?.cancel();
    if (_portal.isShowing || !mounted) return;
    _place();
    _scroll = Scrollable.maybeOf(context)?.position?..addListener(_scrolled);
    _portal.show();
    _shown.value = true;
  }

  void _leave() {
    _leaving?.cancel();
    // 從表格移到工具列中間隔著幾像素，留一小段時間。
    _leaving = Timer(const Duration(milliseconds: 160), () {
      if (!_over && !_onTools && !_held && !_keyed) _close();
    });
  }

  void _close() {
    _leaving?.cancel();
    _scroll?.removeListener(_scrolled);
    _scroll = null;
    _over = false;
    _onTools = false;
    if (!mounted || !_portal.isShowing) return;
    _portal.hide();
    _shown.value = false;
  }

  void _scrolled() {
    if (!_keyed) return _close();
    // 用鍵盤移過來時頁面會捲到看得見：工具列跟著重新擺。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _portal.isShowing) setState(_place);
    });
  }

  void _focusChanged(bool focused) {
    _keyed = focused && KeyModality.instance.keyboard.value;
    if (_keyed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _keyed) _open();
      });
    } else {
      _leave();
    }
  }

  /// 工具列大約多大（排版前先估，寬鬆一點）。
  Size get _toolbarSize => Size((_data.chartColumns.isEmpty ? 128 : 182) * _px, 28 * _px);

  /// 決定工具列放哪裡：預設在右上方外側，不改變任何東西的位置；那一塊有上一段的字時換到右側外面，不蓋住字。
  void _place() {
    final frame = _table.context?.findRenderObject();
    final overlay = Overlay.of(context).context.findRenderObject();
    if (frame is! RenderBox || overlay is! RenderBox) return;
    final box = Scrollable.maybeOf(context)?.context.findRenderObject();
    final view = box is RenderBox && box.hasSize
        ? MatrixUtils.transformRect(box.getTransformTo(overlay), Offset.zero & box.size)
        : Offset.zero & overlay.size;
    final table = MatrixUtils.transformRect(frame.getTransformTo(overlay), Offset.zero & frame.size);
    final size = _toolbarSize;
    final right = _toolbarRight(table, view);
    final area = Rect.fromLTRB(right - size.width, table.top - size.height - 3 * _px, right, table.top - 1);
    _view = view;
    _beside = area.top < view.top || _hasText(overlay, overlay, area);
  }

  /// 工具列的右緣：對齊表格的右緣；表格比工具列窄時從表格的左緣往右排。
  double _toolbarRight(Rect table, Rect view) =>
      math.min(view.right - 2 * _px, math.max(table.right, table.left + _toolbarSize.width));

  Widget _toolbar(BuildContext context, OverlayChildLayoutInfo info) {
    final table = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final view = _view ?? Offset.zero & info.overlaySize;
    if (!table.isFinite || table.isEmpty || !table.overlaps(view)) return const SizedBox.shrink();
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = _px;
    Widget button(TapIcon icon, String label, String semantics, VoidCallback onTap) {
      final child = _CodeHeaderButton(
        px: k,
        touch: false,
        fg: c.fg2,
        icon: icon,
        label: _beside ? '' : label,
        semantics: semantics,
        onTap: onTap,
      );
      return _beside ? TitleTip(message: semantics, child: child) : child;
    }

    final buttons = [
      if (_data.chartColumns.isNotEmpty)
        button(TapIcon.chartColumn, '图表', '查看图表', () => _change(() => widget.state.showChart(_data), _segment)),
      _CopyButton(
        px: k,
        touch: false,
        compact: _beside,
        text: _copyText,
        onHold: (hold) {
          _held = hold;
          if (!hold) _leave();
        },
      ),
      button(TapIcon.maximize2, '整页', '整页查看表格', _openPage),
    ];
    final strip = SelectionContainer.disabled(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: c.panelBg,
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          border: Border.all(color: c.border, width: k),
          boxShadow: theme.shadows.buttonShadow,
        ),
        child: Padding(
          padding: EdgeInsets.all(2 * k),
          child: Flex(
            direction: _beside ? Axis.vertical : Axis.horizontal,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (index, child) in buttons.indexed)
                FocusTraversalOrder(order: NumericFocusOrder(100.0 + index), child: child),
            ],
          ),
        ),
      ),
    );
    final child = MouseRegion(
      onEnter: (_) {
        _onTools = true;
        _leaving?.cancel();
      },
      onExit: (_) {
        _onTools = false;
        _leave();
      },
      // 跟表格之間的空隙也算在工具列上，移過去時不會收起。
      child: Padding(
        padding: _beside ? EdgeInsets.only(left: 4 * k) : EdgeInsets.only(bottom: 3 * k),
        child: Semantics(
          container: true,
          explicitChildNodes: true,
          label: '表格操作',
          child: _Appear(child: strip),
        ),
      ),
    );
    if (!_beside) {
      return Positioned(
        right: info.overlaySize.width - _toolbarRight(table, view),
        bottom: info.overlaySize.height - table.top,
        child: child,
      );
    }
    // 表格的頂端捲出畫面時停在看得到的地方。
    final width = 34 * k;
    return Positioned(
      left: math.min(table.right, view.right - width - 2 * k),
      top: math.max(table.top, view.top + 6 * k),
      child: child,
    );
  }

  /// 換成圖表或換回表格；鍵盤操作時焦點跟著移到 [next]。
  void _change(VoidCallback change, FocusNode next) {
    final keyboard = KeyModality.instance.keyboard.value;
    _close();
    change();
    if (!keyboard) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && next.context != null) next.requestFocus();
    });
  }

  String _copyText({required bool csv}) => _tableText(_data, widget.state, widget.source, csv: csv);

  // ---- 整頁 ----

  void _openPage() {
    _close();
    final title = '表格（${_data.rowCount} 行）';
    final mobile = UiScale.mobileOf(context);
    Widget page(BuildContext context) => _TablePage(
      node: widget.node,
      style: widget.style,
      builder: widget.builder,
      data: _data,
      state: widget.state,
      text: _copyText,
      copy: !mobile,
    );
    if (!mobile) {
      unawaited(showSheet<void>(context, title: title, width: 960, builder: page));
      return;
    }
    // 推入的一頁蓋住輸入框：鍵盤先收起。
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(
      showPageSheet<void>(
        context,
        title: title,
        builder: page,
        action: (context) =>
            _CopyButton(px: UiScale.touchOf(context) ? 1 : desktopPx, touch: UiScale.touchOf(context), text: _copyText),
      ),
    );
  }

  /// 有選取的字嗎（選字的選單裡有「复制」）。
  bool _selecting() {
    final region = context.findAncestorStateOfType<SelectableRegionState>();
    return region != null && region.contextMenuButtonItems.any((item) => item.type == ContextMenuButtonType.copy);
  }

  String get _label => '表格，${widget.rows.length - 1} 行 ${widget.rows.first.length} 列';

  @override
  Widget build(BuildContext context) {
    final colors = widget.builder.colors;
    if (UiScale.touchOf(context)) {
      // 觸控：短按打開整頁。包在橫向捲動區裡面，滑動、慣性捲動中的按下都不算；連結與檔案膠囊、長按選字在競技場裡比它優先。
      return _TableView(
        rows: widget.rows,
        colors: colors,
        content: (table) => Semantics(
          container: true,
          explicitChildNodes: true,
          label: _label,
          hint: '打开整页，可排序、查看图表与复制',
          onTap: _openPage,
          child: RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            gestures: {
              _PageTap: GestureRecognizerFactoryWithHandlers<_PageTap>(
                () => _PageTap(debugOwner: this),
                (recognizer) => recognizer
                  ..selecting = _selecting
                  ..onTap = _openPage,
              ),
            },
            child: table,
          ),
        ),
      );
    }
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) {
        final state = widget.state;
        // 還沒動過的表格不必讀每一格的字。
        final idle = state.sort == null && state._mode == _TableMode.table;
        final mode = idle || widget.found ? _TableMode.table : state.modeOf(_data);
        if (mode != _TableMode.table) return _chart(colors, mode);
        return _TableView(
          rows: idle ? widget.rows : _sortedRows(widget.rows, _data, state.sort),
          colors: colors,
          frame: _frame,
          header: (column, box, cell) => _SortHeader(
            key: ValueKey(column),
            label: _headers[column],
            column: column,
            box: box,
            align: widget.rows.first[column].align,
            sort: state.sort,
            active: _shown,
            px: _px,
            onTap: () => state.sortBy(column),
            child: cell,
          ),
        );
      },
    );
  }

  Widget _frame(Widget table) => FocusTraversalGroup(
    policy: OrderedTraversalPolicy(),
    child: Focus(
      canRequestFocus: false,
      skipTraversal: true,
      includeSemantics: false,
      onFocusChange: _focusChanged,
      child: FloatPortal.layoutBuilder(
        controller: _portal,
        overlayChildBuilder: _toolbar,
        child: MouseRegion(
          opaque: false,
          onHover: _hover,
          onExit: (_) {
            _over = false;
            _leave();
          },
          // Tab 先停在整張表格（工具列與表頭的箭頭這時才出現），接著是表頭、工具列，最後是格子裡的連結。
          child: FocusTraversalOrder(
            order: const NumericFocusOrder(0),
            child: FocusTap(
              focusNode: _table,
              onTap: _openPage,
              space: false,
              radius: TapSizes.radiusMd,
              unit: _px,
              child: FocusTraversalOrder(
                order: const NumericFocusOrder(200),
                child: Semantics(
                  container: true,
                  explicitChildNodes: true,
                  label: _label,
                  hint: '打开整页',
                  onTap: _openPage,
                  child: table,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  /// 圖表：同一個框裡換掉表格，分段選擇在左、複製與整頁在右，欄位在下面一排。
  Widget _chart(TapColors colors, _TableMode mode) {
    final k = _px;
    return SelectionContainer.disabled(
      child: Container(
        padding: EdgeInsets.fromLTRB(10 * k, 8 * k, 10 * k, 12 * k),
        decoration: BoxDecoration(
          color: colors.panelBg,
          border: Border.all(color: colors.border),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _ModeSegment(
                      px: k,
                      touch: false,
                      value: mode,
                      focus: _segment,
                      onChanged: (next) {
                        if (next == _TableMode.table) return _change(() => widget.state.show(next), _table);
                        widget.state.show(next);
                      },
                    ),
                  ),
                ),
                _CopyButton(px: k, touch: false, text: _copyText),
                _CodeHeaderButton(
                  px: k,
                  touch: false,
                  fg: colors.fg2,
                  icon: TapIcon.maximize2,
                  label: '整页',
                  semantics: '整页查看表格',
                  onTap: _openPage,
                ),
              ],
            ),
            SizedBox(height: 8 * k),
            _ColumnPicks(px: k, touch: false, data: _data, state: widget.state),
            SizedBox(height: 12 * k),
            _TableChart(px: k, data: _data, state: widget.state, mode: mode),
          ],
        ),
      ),
    );
  }
}

List<List<_Cell>> _sortedRows(List<List<_Cell>> rows, TableData data, TableSort? sort) =>
    sort == null ? rows : [rows.first, for (final row in data.order(sort)) rows[row + 1]];

/// 複製的內容照現在的順序；沒排序時 Markdown 就是原文。
String _tableText(TableData data, _TableState state, String source, {required bool csv}) {
  final order = data.order(state.sort);
  return csv ? data.csv(order) : reorderTableSource(source.split('\n'), order);
}

/// [area]（[root] 的座標）裡有沒有字：從上往下只看跟它重疊的那幾塊。
bool _hasText(RenderObject node, RenderObject root, Rect area) {
  if (node is RenderBox) {
    if (!node.hasSize) return false;
    final transform = node.getTransformTo(root);
    if (!MatrixUtils.transformRect(transform, Offset.zero & node.size).overlaps(area)) return false;
    if (node is RenderParagraph) {
      final all = TextSelection(baseOffset: 0, extentOffset: node.text.toPlainText().length);
      if (node
          .getBoxesForSelection(all)
          .any((box) => MatrixUtils.transformRect(transform, box.toRect()).overlaps(area))) {
        return true;
      }
    }
  }
  var found = false;
  void visit(RenderObject child) => found = found || _hasText(child, root, area);
  // 清單留著的、已經捲出去的那幾項沒有位置，只看排在畫面上的。
  node is RenderSliver ? node.visitChildrenForSemantics(visit) : node.visitChildren(visit);
  return found;
}

/// 出現時淡入。
class _Appear extends StatelessWidget {
  const _Appear({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(begin: 0, end: 1),
    duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : TapMotion.fast,
    builder: (context, opacity, child) => Opacity(opacity: opacity, alwaysIncludeSemantics: true, child: child),
    child: child,
  );
}

/// 一格能點的表頭：點擊依序是升序、降序、還原。箭頭畫在字的右邊（放不下時在右側的內距裡），不佔位置，欄寬與高度不變；
/// 沒排序的欄只在 [active] 時露出，正在排序的一直看得到。
class _SortHeader extends StatefulWidget {
  const _SortHeader({
    super.key,
    required this.label,
    required this.column,
    required this.box,
    required this.align,
    required this.sort,
    required this.active,
    required this.px,
    required this.onTap,
    required this.child,
  });

  final String label;
  final int column;
  final _HeaderBox box;
  final TextAlign align;
  final TableSort? sort;

  /// 露出箭頭、可以用 Tab 移到；null 是一直露出（整頁）。
  final ValueListenable<bool>? active;
  final double px;
  final VoidCallback onTap;
  final Widget child;

  @override
  State<_SortHeader> createState() => _SortHeaderState();
}

class _SortHeaderState extends State<_SortHeader> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final sort = widget.sort?.column == widget.column ? widget.sort : null;
    final size = 10 * widget.px;
    final (:width, :text, :line) = widget.box;
    // 字排到哪裡（內距 11）；字換行或靠右時箭頭放在右側的內距裡。
    final end = switch (widget.align) {
      TextAlign.right => width,
      TextAlign.center => (width + text) / 2,
      _ => 11 + text,
    };
    final left = math.min(end + 2, width - size - 0.5);
    // 平常只有字與點擊；箭頭與鍵盤的焦點外框等工具列出現才疊上去（長對話裡表格多，每格表頭都先備著會拖慢捲動）。疊在旁邊，
    // 不包住字：字不重新掛載，選好的字不會掉。
    Widget build(BuildContext context, bool active, Widget? child) => Stack(
      fit: StackFit.passthrough,
      children: [
        child!,
        if (active || sort != null)
          Positioned(
            left: left,
            top: 7 + (line - size) / 2,
            child: ExcludeSemantics(
              child: IgnorePointer(
                child: _Appear(
                  child: Opacity(
                    opacity: sort != null || _hover ? 1 : 0.6,
                    child: TapIconView(
                      sort == null
                          ? TapIcon.chevronsUpDown
                          : sort.descending
                          ? TapIcon.arrowDown
                          : TapIcon.arrowUp,
                      size: size,
                      stroke: sort == null ? null : 2.6,
                      color: sort == null ? c.mutedFg : c.brand,
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (active)
          Positioned.fill(
            child: FocusTraversalOrder(
              order: NumericFocusOrder(1.0 + widget.column),
              child: FocusTap(
                onTap: widget.onTap,
                radius: TapSizes.radiusXs,
                unit: widget.px,
                ring: const RingStyle(offset: -3),
                child: const SizedBox.expand(),
              ),
            ),
          ),
      ],
    );
    final cell = ExcludeSemantics(child: widget.child);
    return Semantics(
      container: true,
      button: true,
      label: widget.label,
      value: sort == null ? '未排序' : (sort.descending ? '降序' : '升序'),
      hint: '更改排序',
      onTap: widget.onTap,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          gestures: {
            _HeaderTap: GestureRecognizerFactoryWithHandlers<_HeaderTap>(
              () => _HeaderTap(debugOwner: this),
              (recognizer) => recognizer.onTap = widget.onTap,
            ),
          },
          child: widget.active == null
              ? build(context, true, cell)
              : ValueListenableBuilder(valueListenable: widget.active!, builder: build, child: cell),
        ),
      ),
    );
  }
}

/// 觸控短按表格。已經有選取的字時不接：那一下照選字區自己的規則（取消選取、收起選單）。
class _PageTap extends TapGestureRecognizer {
  _PageTap({super.debugOwner});

  bool Function()? selecting;

  @override
  bool isPointerAllowed(PointerDownEvent event) => super.isPointerAllowed(event) && !(selecting?.call() ?? false);
}

/// 表頭的點擊：跟連結一樣，按著拖還是選字。快速再點一次時一按下就勝出，不然外層的選字區把它當成雙擊選詞，第二下排不了序。
class _HeaderTap extends TapGestureRecognizer {
  _HeaderTap({super.debugOwner});

  Duration? _last;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    final last = _last;
    _last = event.timeStamp;
    if (event.kind == PointerDeviceKind.mouse && last != null && event.timeStamp - last < kDoubleTapTimeout * 2) {
      resolve(GestureDisposition.accepted);
    }
  }
}

/// 「复制」：選單裡挑 Markdown 或 CSV，複製之後顯示「已复制」。選單不蓋住正在看的那幾欄：往上開，
/// 上面放不下、或按鈕在表格右側外面時才往下。
class _CopyButton extends StatefulWidget {
  const _CopyButton({required this.px, required this.touch, required this.text, this.compact = false, this.onHold});

  final double px;
  final bool touch;
  final String Function({required bool csv}) text;

  /// 只有圖示。
  final bool compact;

  /// 選單開著、剛複製完還顯示著「已复制」：外面先不要收起這顆按鈕。
  final ValueChanged<bool>? onHold;

  @override
  State<_CopyButton> createState() => _CopyButtonState();
}

class _CopyButtonState extends State<_CopyButton> {
  var _copied = false;
  var _menu = false;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _copy({required bool csv}) async {
    await Clipboard.setData(ClipboardData(text: widget.text(csv: csv)));
    if (!mounted) return;
    _timer?.cancel();
    setState(() => _copied = true);
    widget.onHold?.call(true);
    _timer = Timer(const Duration(milliseconds: 1500), () {
      if (!mounted) return;
      setState(() => _copied = false);
      if (!_menu) widget.onHold?.call(false);
    });
  }

  void _open() {
    final rect = overlayRect(context);
    final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    // 只有圖示的那一排在表格右側外面：右邊放得下時往下開，不蓋住上一段的字。兩項的選單大約 170×96。
    final outside = widget.compact && rect.left + 170 * widget.px < overlay.size.width;
    final above = !outside && rect.top - 96 * widget.px > FloatHost.verticalInsetsOf(context).top;
    _menu = true;
    widget.onHold?.call(true);
    showContextMenu(
      context,
      x: rect.left,
      y: above ? overlay.size.height : rect.bottom + 4,
      flipY: rect.top - 4,
      dropdown: true,
      onClose: () {
        _menu = false;
        if (mounted && !_copied) widget.onHold?.call(false);
      },
      items: [
        MenuEntry(id: 'markdown', label: '复制为 Markdown', icon: TapIcon.fileText, run: () => _copy(csv: false)),
        MenuEntry(id: 'csv', label: '复制为 CSV', icon: TapIcon.columns3, run: () => _copy(csv: true)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final label = _copied ? '已复制' : '复制';
    final button = _CodeHeaderButton(
      px: widget.px,
      touch: widget.touch,
      fg: c.fg2,
      icon: _copied ? TapIcon.check : TapIcon.copy,
      label: widget.compact ? '' : label,
      semantics: _copied ? '已复制' : '复制表格',
      activeColor: _copied ? c.success : null,
      menu: !widget.compact,
      onTap: _open,
    );
    if (widget.compact) return TitleTip(message: '复制表格', child: button);
    return widget.touch ? TouchHitPad(minWidth: 44, minHeight: 44, child: button) : button;
  }
}

/// 「表格｜长条图｜折线图」。
class _ModeSegment extends StatelessWidget {
  const _ModeSegment({required this.px, required this.touch, required this.value, required this.onChanged, this.focus});

  final double px;
  final bool touch;
  final _TableMode value;
  final ValueChanged<_TableMode> onChanged;

  /// 選中的那一段的焦點。
  final FocusNode? focus;

  static const _names = {_TableMode.table: '表格', _TableMode.bar: '长条图', _TableMode.line: '折线图'};

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final radius = BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * px);
    return SelectionContainer.disabled(
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        label: '显示方式',
        child: Container(
          padding: EdgeInsets.all(2 * px),
          decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * px)),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 2 * px,
            children: [
              for (final MapEntry(key: mode, value: name) in _names.entries)
                FocusTap(
                  focusNode: mode == value ? focus : null,
                  onTap: () => onChanged(mode),
                  radius: TapSizes.radiusXs * 6 / 5 * px,
                  unit: px,
                  child: Semantics(
                    container: true,
                    inMutuallyExclusiveGroup: true,
                    checked: mode == value,
                    label: name,
                    onTap: () => onChanged(mode),
                    excludeSemantics: true,
                    child: NoSelectTap(
                      onTap: () => onChanged(mode),
                      child: Container(
                        height: touch ? 32 : 22 * px,
                        padding: EdgeInsets.symmetric(horizontal: (touch ? 14 : 9) * px),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: mode == value ? (theme.dark ? c.borderStrong : c.panelBg) : null,
                          borderRadius: radius,
                          boxShadow: mode == value && !theme.dark
                              ? [BoxShadow(color: c.border, spreadRadius: px)]
                              : null,
                        ),
                        child: Text(
                          name,
                          maxLines: 1,
                          style: TapText.sans(
                            touch ? 12.0714 : 11.1429,
                            height: 16.7143,
                            weight: mode == value ? FontWeight.w500 : FontWeight.w400,
                            color: mode == value ? c.fg : c.mutedFg,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 圖表畫哪一欄（最多兩欄），前面的色塊就是圖例；只有一欄時只是圖例。
class _ColumnPicks extends StatelessWidget {
  const _ColumnPicks({required this.px, required this.touch, required this.data, required this.state});

  final double px;
  final bool touch;
  final TableData data;
  final _TableState state;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final palette = chartPalette(context);
    final slots = {for (final pick in state.picks(data)) pick.column: pick.slot};
    final single = data.chartColumns.length == 1;
    return SelectionContainer.disabled(
      child: Wrap(
        spacing: 6 * px,
        runSpacing: 6 * px,
        children: [
          for (final column in data.chartColumns)
            () {
              final slot = slots[column];
              final name = _oneLine(data.columns[column].header, column);
              final pill = Container(
                height: (touch ? 30 : 22) * px,
                padding: EdgeInsets.symmetric(horizontal: (touch ? 11 : 8) * px),
                decoration: single
                    ? null
                    : BoxDecoration(
                        color: slot == null ? null : c.surface,
                        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                        border: Border.all(color: slot == null ? c.border : c.borderStrong, width: px),
                      ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6 * px,
                  children: [
                    Container(
                      width: 8 * px,
                      height: 8 * px,
                      decoration: BoxDecoration(
                        color: slot == null ? null : palette.category(slot),
                        border: slot == null ? Border.all(color: c.borderStrong, width: px) : null,
                        borderRadius: BorderRadius.circular(2 * px),
                      ),
                    ),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: 160 * px),
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(
                          touch ? 12.0714 : 11.1429,
                          height: 16.7143,
                          color: slot == null ? c.mutedFg : c.fg,
                        ),
                      ),
                    ),
                  ],
                ),
              );
              if (single) return pill;
              void toggle() => state.pick(column, data);
              return FocusTap(
                onTap: toggle,
                radius: 11 * px,
                unit: px,
                child: Semantics(
                  container: true,
                  button: true,
                  toggled: slot != null,
                  label: '数据列 $name',
                  onTap: toggle,
                  excludeSemantics: true,
                  child: TouchHitPad(
                    minHeight: touch ? 40 : 0,
                    child: NoSelectTap(onTap: toggle, child: pill),
                  ),
                ),
              );
            }(),
        ],
      ),
    );
  }
}

String _oneLine(String text, int index) {
  final line = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return line.isEmpty ? '第 ${index + 1} 列' : line;
}

/// 圖表本身（[TrendLineChart]、[RankedBarList]）：照表格現在的順序，合計那幾列不畫。兩欄單位相同時用同一個比例尺；不同時
/// 分成兩張，各有各的刻度，不畫雙軸。
class _TableChart extends StatelessWidget {
  const _TableChart({required this.px, required this.data, required this.state, required this.mode});

  final double px;
  final TableData data;
  final _TableState state;
  final _TableMode mode;

  @override
  Widget build(BuildContext context) {
    final rows = [
      for (final row in data.order(state.sort))
        if (row < data.bodyCount) row,
    ];
    final labels = data.columns[data.labelColumn].cells;
    final names = [for (final row in rows) labels[row].trim().isEmpty ? '第 ${row + 1} 行' : _oneLine(labels[row], row)];
    final picks = state.picks(data);
    final child = mode == _TableMode.line ? _lines(context, rows, names, picks) : _bars(context, rows, names, picks);
    return SelectionContainer.disabled(
      child: Semantics(container: true, explicitChildNodes: true, label: '图表', child: child),
    );
  }

  double _most(Iterable<TableNumbers> numbers, List<int> rows) {
    var most = 0.0;
    for (final each in numbers) {
      for (final row in rows) {
        most = math.max(most, each.values[row] ?? 0);
      }
    }
    return most;
  }

  Widget _bars(BuildContext context, List<int> rows, List<String> names, List<({int column, int slot})> picks) {
    final palette = chartPalette(context);
    final numbers = [for (final pick in picks) data.columns[pick.column].numbers!];
    final shared = numbers.length > 1 && numbers.first.family == numbers.last.family ? _most(numbers, rows) : null;
    final lists = [
      for (final (index, pick) in picks.indexed)
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * px,
          children: [
            if (picks.length > 1) _title(context, pick.column, palette.category(pick.slot)),
            RankedBarList(
              sort: false,
              color: palette.category(pick.slot),
              max: shared,
              items: [
                for (final (at, row) in rows.indexed)
                  (
                    name: names[at],
                    value: numbers[index].values[row] ?? 0,
                    text: numbers[index].values[row] == null
                        ? '—'
                        : _oneLine(data.columns[pick.column].cells[row], pick.column),
                    mark: null,
                  ),
              ],
            ),
          ],
        ),
    ];
    if (lists.length == 1) return lists.single;
    return LayoutBuilder(
      builder: (context, box) => box.maxWidth < 640 * px
          ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 18 * px, children: lists)
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 24 * px,
              children: [for (final list in lists) Expanded(child: list)],
            ),
    );
  }

  Widget _lines(BuildContext context, List<int> rows, List<String> names, List<({int column, int slot})> picks) {
    final palette = chartPalette(context);
    final byFamily = <String, List<({int column, int slot})>>{};
    for (final pick in picks) {
      byFamily.putIfAbsent(data.columns[pick.column].numbers!.family, () => []).add(pick);
    }
    final groups = [
      for (final group in byFamily.values)
        () {
          final numbers = [for (final pick in group) data.columns[pick.column].numbers!];
          final scale = TableScale.of(numbers);
          return (picks: group, numbers: numbers, scale: scale, top: niceCeiling(scale.shown(_most(numbers, rows))));
        }(),
    ];
    // 上下兩張的刻度一樣寬，同一個名稱才對得齊。
    final axisWidth = _axisWidth(context, [
      for (final group in groups) ...[group.scale.write(group.top), group.scale.write(group.top / 2)],
    ]);
    final labels = [for (final name in names) _clip(name, 16)];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 18 * px,
      children: [
        for (final (:picks, :numbers, :scale, :top) in groups)
          TrendLineChart(
            labels: labels,
            series: [
              for (final (index, pick) in picks.indexed)
                (
                  name: _oneLine(data.columns[pick.column].header, pick.column),
                  color: palette.category(pick.slot),
                  values: [
                    for (final row in rows)
                      numbers[index].values[row] == null ? null : scale.shown(numbers[index].values[row]!),
                  ],
                ),
            ],
            format: scale.write,
            maxValue: top,
            height: 160,
            legend: false,
            showMeanLine: false,
            latestNote: null,
            zeroLabel: '0',
            axisWidth: axisWidth,
            semanticsLabel: [for (final pick in picks) _oneLine(data.columns[pick.column].header, pick.column)]
                .join('、'),
          ),
      ],
    );
  }

  /// 刻度那一欄多寬：照要寫的字量（[TrendLineChart] 的刻度是 9.75 的等寬數字），單位長的不被截掉。
  double _axisWidth(BuildContext context, List<String> texts) {
    final style = TapText.sans(9.75, height: 14.625).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    var width = 0.0;
    for (final text in texts) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: MediaQuery.textScalerOf(context),
      )..layout();
      width = math.max(width, painter.width);
      painter.dispose();
    }
    return math.max(28, width / cssPx(context) + 2);
  }

  Widget _title(BuildContext context, int column, Color color) => Row(
    spacing: 6 * px,
    children: [
      LegendMark(color: color),
      Expanded(
        child: Text(
          _oneLine(data.columns[column].header, column),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w600, color: TapTheme.colorsOf(context).fg),
        ),
      ),
    ],
  );
}

/// 字大約佔幾個半形字寬（中日韓的字算兩個）。
int _cells(String text) => text.runes.fold(0, (sum, rune) => sum + ((_cjkBase(rune) ?? false) ? 2 : 1));

/// 橫軸只有頭、中、尾三個名稱，太長時截短，不擠在一起。
String _clip(String text, int cells) {
  if (_cells(text) <= cells) return text;
  final out = StringBuffer();
  var used = 1;
  for (final rune in text.runes) {
    used += (_cjkBase(rune) ?? false) ? 2 : 1;
    if (used > cells) break;
    out.writeCharCode(rune);
  }
  return '$out…';
}

/// 整頁：全部的欄與列；圖表模式時圖表在上、完整的表格在下。電腦是對話框，手機是從右側推入的一頁（複製在標題列右上角）。
/// 跟原位置的表格同一個狀態，在這裡排序，關閉後原位置也照同樣的順序（手機原位置一律是原本的順序）。
class _TablePage extends StatefulWidget {
  const _TablePage({
    required this.node,
    required this.style,
    required this.builder,
    required this.data,
    required this.state,
    required this.text,
    required this.copy,
  });

  final md.Element node;
  final _Style style;
  final _Builder builder;
  final TableData data;
  final _TableState state;
  final String Function({required bool csv}) text;

  /// 「复制」排在內容上面一列（標題列沒有放的地方時）。
  final bool copy;

  @override
  State<_TablePage> createState() => _TablePageState();
}

class _TablePageState extends State<_TablePage> {
  // 原位置那一份的點擊辨識器跟著那一則內容收掉（內容更新、捲出畫面），整頁自己畫一份。
  var _recognizers = <GestureRecognizer>[];
  var _rows = const <List<_Cell>>[];
  Object? _rowsFor;
  final _focus = FocusNode(debugLabel: 'table-page-selection', skipTraversal: true);

  @override
  void dispose() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _focus.dispose();
    super.dispose();
  }

  List<List<_Cell>> _build(BuildContext context, PartStyle part) {
    final colors = TapTheme.colorsOf(context);
    final key = (colors, part, Object.hashAll(PartScope.chainOf(context)));
    if (key == _rowsFor) return _rows;
    _rowsFor = key;
    final old = _recognizers;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final recognizer in old) {
        recognizer.dispose();
      }
    });
    _recognizers = [];
    final from = widget.builder;
    final builder = _Builder(
      colors: colors,
      size: from.size,
      codeSize: from.codeSize,
      px: from.px,
      face: from.face,
      height: from.height,
      color: from.color,
      highlight: from.highlight,
      formula: from.formula,
      dark: TapTheme.of(context).dark,
      files: from.files,
      // 檔案在這一頁底下打開：先收起。
      onFile: (path, line, endLine) {
        Navigator.of(context).pop();
        from.onFile(path, line, endLine);
      },
      onLink: from.onLink,
      image: from.image,
      richImage: from.richImage,
      richPreview: from.richPreview,
      recognizers: _recognizers,
      theme: (nodes) => PartScope.resolve(context, nodes),
      root: part,
      context: context,
    );
    final style = builder.rootStyle.copyWith(size: widget.style.size);
    return _rows = builder.inside(PartNode.tag('table'), () => builder._tableRows(widget.node, style));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.state,
    builder: (context, _) {
      final touch = UiScale.touchOf(context);
      final k = touch ? 1.0 : desktopPx;
      final (data, state) = (widget.data, widget.state);
      final mode = state.modeOf(data);
      final chart = mode != _TableMode.table;
      final side = (touch ? 14 : 20) * k;
      return SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(side, 12 * k, side, 20 * k + MediaQuery.paddingOf(context).bottom),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (data.chartColumns.isNotEmpty || widget.copy)
              Padding(
                padding: EdgeInsets.only(bottom: 12 * k),
                child: Row(
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: data.chartColumns.isEmpty
                            ? null
                            : _ModeSegment(px: k, touch: touch, value: mode, onChanged: state.show),
                      ),
                    ),
                    if (widget.copy) _CopyButton(px: k, touch: touch, text: widget.text),
                  ],
                ),
              ),
            if (chart) ...[
              _ColumnPicks(px: k, touch: touch, data: data, state: state),
              SizedBox(height: 14 * k),
              _TableChart(px: k, data: data, state: state, mode: mode),
              SizedBox(height: 20 * k),
            ],
            SelectionArea(
              focusNode: _focus,
              child: ThemePart(
                part: 'markdown',
                effects: false,
                builder: (context, part) {
                  final rows = _build(context, part);
                  return _TableView(
                    rows: _sortedRows(rows, data, state.sort),
                    colors: TapTheme.colorsOf(context),
                    header: (column, box, cell) => _SortHeader(
                      key: ValueKey(column),
                      label: data.columns[column].header,
                      column: column,
                      box: box,
                      align: rows.first[column].align,
                      sort: state.sort,
                      active: null,
                      px: k,
                      onTap: () => state.sortBy(column),
                      child: cell,
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      );
    },
  );
}
