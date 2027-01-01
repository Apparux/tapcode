// 對話內搜尋的搜尋列與打開它的圓鈕（web/src/ChatSearch.tsx 的 bar、button 與 styles.css 的 `.chat-find*`）。打字不搜，
// 按「搜索」或 Enter 才開始；Enter 往更早的一處、Shift+Enter 往更新的一處，Esc 關閉。搜尋的狀態、找符合處、捲過去在
// 對話視圖（conversation.dart）。兩種範圍：「已加载」搜讀進來的紀錄，還有更早的紀錄時提示；「全部记录」搜會話綁定的
// 那一份對話（後端的搜尋索引，只有提問與回覆），列出每一處，點了才往前讀到那裡、捲過去。
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../logic/chat_find.dart';
import '../../logic/format.dart' show clock;
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart' show ThemeBackdrop;
import '../../ui/controls.dart' show Spinner, TouchHitPad, mix;
import '../../ui/cursor_blink.dart';
import '../../ui/float_portal.dart' show RouteBackScope;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/press_fill.dart';
import '../../ui/theme_part.dart';
import '../../ui/theme_surface.dart' show PanelBackdrop, panelGlass;
import '../../platform/text_input.dart';
import '../../ui/ui_scale.dart';

/// 「全部记录」送出的字與結果：[results] 與 [error] 都是 null 時正在搜。
typedef RemoteFound = ({String query, RemoteResults? results, String? error});

/// 搜尋列（`.chat-find`）：在對話上方，寬度跟對話欄一樣、置中，底下一條框線。
class ChatSearchBar extends StatefulWidget {
  const ChatSearchBar({
    super.key,
    required this.controller,
    required this.focus,
    required this.count,
    required this.canMove,
    required this.note,
    required this.loadingOlder,
    required this.onSubmit,
    required this.onMove,
    required this.onClose,
    required this.onOlder,
    this.remote = false,
    this.all = false,
    this.onScope,
    this.found,
    this.selected,
    this.locatingAt,
    this.lost,
    this.onPick,
  });

  final TextEditingController controller;
  final FocusNode focus;

  /// 「2 / 5」「无结果」；沒送出過是空的。
  final String count;
  final bool canMove;

  /// 還有更早的紀錄沒讀進來時的說明（「只搜索了已加载的记录」「已加载的记录中没有找到」），沒有時是 null。
  final String? note;
  final bool loadingOlder;
  final VoidCallback onSubmit;

  /// 往更早（1）或更新（−1）的一處。
  final ValueChanged<int> onMove;
  final VoidCallback onClose;
  final VoidCallback onOlder;

  /// 有「全部记录」可以選（會話對上了 CLI 的紀錄）；[all] 是現在選的範圍。換範圍時有字就照新的範圍再搜一次。
  final bool remote;
  final bool all;
  final ValueChanged<bool>? onScope;

  /// 「全部记录」的結果、選中的那一處、正在往前讀到哪一處、定位不到的原因。
  final RemoteFound? found;
  final int? selected;
  final int? locatingAt;
  final String? lost;
  final ValueChanged<int>? onPick;

  @override
  State<ChatSearchBar> createState() => _ChatSearchBarState();
}

class _ChatSearchBarState extends State<ChatSearchBar> {
  /// 送出時的字：輸入框的字改過了，Enter 先搜，下一次才移動。
  String? _sent;
  String _lastText = '';
  Timer? _debounce;

  /// 手機端點選「全部记录」命中項後將結果清單折攏為單行提示條。
  var _resultsCollapsed = false;

  bool get _composing {
    final range = widget.controller.value.composing;
    return range.isValid && !range.isCollapsed;
  }

  @override
  void initState() {
    super.initState();
    _lastText = _text;
    widget.controller.addListener(_changed);
    widget.focus.addListener(_changed);
  }

  @override
  void didUpdateWidget(ChatSearchBar old) {
    super.didUpdateWidget(old);
    if (old.found != widget.found || old.all != widget.all) {
      _resultsCollapsed = false;
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    widget.controller.removeListener(_changed);
    widget.focus.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final next = _text;
    final composing = _composing;
    if (!composing && next != _lastText) {
      _lastText = next;
      _debounce?.cancel();
      if (next.isNotEmpty) {
        _debounce = Timer(const Duration(milliseconds: 250), () {
          if (!mounted) return;
          if (_text == next && _sent != next && !_composing) {
            _submit();
          }
        });
      } else if (_sent != null && _sent!.isNotEmpty) {
        _debounce = Timer(const Duration(milliseconds: 250), () {
          if (!mounted) return;
          if (_text.isEmpty && _sent != null && _sent!.isNotEmpty) _submit();
        });
      }
    }
    if (mounted) setState(() {});
  }

  String get _text => widget.controller.text.trim();

  void _submit() {
    _debounce?.cancel();
    _sent = _text;
    _resultsCollapsed = false;
    widget.onSubmit();
  }

  void _scope(bool all) {
    if (all == widget.all) return;
    _debounce?.cancel();
    _resultsCollapsed = false;
    if (_text.isNotEmpty) _sent = _text;
    widget.onScope?.call(all);
  }

  bool get _searching => widget.found != null && widget.found!.results == null && widget.found!.error == null;

  /// 範圍（`.chat-find-scope`）：已加载｜全部记录（灰底軌道，選中的那一段浮起來）；選「全部记录」時旁邊寫只搜提問與回覆。
  Widget _scopeRow(TapColors c, bool touch, double px) {
    final theme = TapTheme.of(context);
    Widget segment(String label, bool all) {
      final selected = widget.all == all;
      return FocusTap(
        onTap: () => _scope(all),
        radius: innerRadius(TapSizes.radiusSm, 2),
        unit: px,
        child: Semantics(
          container: true,
          inMutuallyExclusiveGroup: true,
          checked: selected,
          button: true,
          label: label,
          onTap: () => _scope(all),
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _scope(all),
            child: Container(
              // 觸控時至少 36 高（34 加軌道的內距）。
              height: touch ? 34 : 26 * 13 / 14,
              padding: EdgeInsets.symmetric(horizontal: touch ? 14 : 10 * px),
              alignment: Alignment.center,
              decoration: selected
                  ? BoxDecoration(
                      color: theme.dark ? c.borderStrong : c.panelBg,
                      borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusSm, 2)),
                    ).shadowed(theme.shadows.cardShadow, theme.shadows.cardInset)
                  : null,
              child: Text(
                label,
                style: TapText.sans(
                  11.6071,
                  weight: selected ? FontWeight.w500 : FontWeight.w400,
                  color: selected ? c.fg : c.mutedFg,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.only(top: 6 * px),
      child: Row(
        spacing: 10 * px,
        children: [
          Container(
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm)),
            child: Semantics(
              label: '搜索范围',
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 2,
                children: [segment('已加载', false), segment('全部记录', true)],
              ),
            ),
          ),
          if (widget.all) Text('只搜索提问与回复', style: TapText.sans(11.1429, color: c.mutedFg)),
        ],
      ),
    );
  }

  /// 「全部记录」的結果（`.chat-find-results`）：搜尋中、失敗、索引正在建立、沒有找到，或一處一列的清單（新的在前，
  /// 太多時在框裡捲）；結果被截斷、定位不到時下面一行說明。
  Widget _results(TapColors c, double px) {
    final found = widget.found!;
    final results = found.results;
    final small = TapText.sans(11.1429, color: c.mutedFg);
    Widget status(String text, {bool error = false, bool spin = false}) => Padding(
      padding: EdgeInsets.fromLTRB(2 * px, 6 * px, 2 * px, 0),
      child: Semantics(
        liveRegion: true,
        child: Row(
          spacing: 6 * px,
          children: [
            if (spin) Spinner(size: 13 * px, color: c.mutedFg),
            Flexible(
              child: Text(text, style: small.copyWith(color: error ? c.destructive : c.mutedFg)),
            ),
          ],
        ),
      ),
    );
    final Widget body;
    if (results == null && found.error == null) {
      body = status('正在搜索全部记录…', spin: true);
    } else if (found.error != null) {
      body = status(found.error!, error: true);
    } else if (results!.busy) {
      body = status('搜索索引正在建立，请稍后再试');
    } else if (results.total == 0) {
      body = status('全部记录中没有找到「${found.query}」');
    } else if (_resultsCollapsed) {
      final touch = UiScale.touchOf(context);
      final count = results.hits.length;
      final label = '展开全部 $count 条匹配结果';
      body = TouchHitPad(
        minHeight: touch ? 40 : 0,
        child: FocusTap(
          onTap: () => setState(() => _resultsCollapsed = false),
          radius: TapSizes.radiusMd,
          unit: px,
          child: Semantics(
            container: true,
            button: true,
            label: label,
            onTap: () => setState(() => _resultsCollapsed = false),
            excludeSemantics: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _resultsCollapsed = false),
              child: Container(
                constraints: BoxConstraints(minHeight: touch ? 38 : 30 * px),
                padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 6 * px),
                decoration: BoxDecoration(
                  color: c.panelBg,
                  border: Border.all(color: c.border, width: px),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd),
                ),
                child: Row(
                  spacing: 6 * px,
                  children: [
                    TapIconView(TapIcon.chevronDown, size: 14 * px, color: c.brand),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(12.0714, weight: FontWeight.w500, color: c.fg2),
                      ),
                    ),
                    if (widget.locatingAt != null)
                      Spinner(size: 12 * px, color: c.mutedFg)
                    else if (widget.selected != null)
                      Text(
                        '${widget.selected! + 1} / $count',
                        style: small.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    } else {
      // 動態扣除軟鍵盤高度（viewInsets.bottom）與頂部安全區，防止結果清單在小屏上溢出。
      final media = MediaQuery.of(context);
      final visible = math.max(120.0, media.size.height - media.viewInsets.bottom - media.padding.top - 220 * px);
      final height = math.min(visible * 0.65, math.min(media.size.height * 0.4, 320 * 13 / 14));
      body = Container(
        constraints: BoxConstraints(maxHeight: height),
        decoration: BoxDecoration(
          color: c.panelBg,
          border: Border.all(color: c.border, width: px),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd),
        ),
        clipBehavior: Clip.antiAlias,
        child: Semantics(
          label: '全部记录中的结果',
          child: ListView.separated(
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            itemCount: results.hits.length,
            separatorBuilder: (_, _) => Container(height: 1, color: c.border),
            itemBuilder: (context, index) => _hit(c, px, results.hits[index], index),
          ),
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.only(top: 6 * px),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          body,
          if (results != null && results.truncated) status('共 ${results.total} 处，只列出最近的 ${results.hits.length} 处'),
          if (widget.lost != null) status(widget.lost!, error: true),
        ],
      ),
    );
  }

  /// 一處（`.chat-find-hit`）：「提问」或「回复」的小標、片段（命中的字淡黃底，最多兩行）、時間（正在往前讀時轉圈）。
  Widget _hit(TapColors c, double px, RemoteHit hit, int index) {
    final selected = index == widget.selected;
    final (before, match, after) = snippetParts(hit);
    final meta = TapText.sans(10.6786, color: c.mutedFg).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final kind = hit.prompt ? (c.brandSoft, c.brand) : (c.muted, c.mutedFg);
    void pick() {
      if (UiScale.mobileOf(context) || UiScale.touchOf(context)) {
        widget.focus.unfocus();
        FocusManager.instance.primaryFocus?.unfocus();
        setState(() => _resultsCollapsed = true);
      }
      widget.onPick?.call(index);
    }

    // 一列一個節點、帶完整的名稱（不然 iOS 上併進搜尋列那一層，點不到這一列）。
    return FocusTap(
      onTap: widget.onPick == null ? null : pick,
      radius: TapSizes.radiusXs * 6 / 5,
      unit: px,
      child: Semantics(
        container: true,
        button: true,
        selected: selected,
        label: '${hit.prompt ? '提问' : '回复'}：${hit.snippet}${hit.at == null ? '' : '，${clock(hit.at!)}'}',
        onTap: widget.onPick == null ? null : pick,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onPick == null ? null : pick,
          child: Container(
            constraints: BoxConstraints(minHeight: 36 * px),
            padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 7 * px),
            color: selected ? c.brandSoft : null,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 8 * px,
              children: [
                Container(
                  margin: EdgeInsets.only(top: 1 * px),
                  padding: EdgeInsets.symmetric(horizontal: 6 * px, vertical: 1 * px),
                  decoration: BoxDecoration(
                    color: kind.$1,
                    borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 3 * px,
                    children: [
                      TapIconView(
                        hit.prompt ? TapIcon.user : TapIcon.messageSquare,
                        size: 12 * px,
                        stroke: 2,
                        color: kind.$2,
                      ),
                      Text(hit.prompt ? '提问' : '回复', style: meta.copyWith(color: kind.$2)),
                    ],
                  ),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(text: before),
                        TextSpan(
                          text: match,
                          style: TextStyle(
                            color: c.fg,
                            fontWeight: tapWeight(FontWeight.w600),
                            backgroundColor: c.warning.withValues(alpha: 0.32),
                          ),
                        ),
                        TextSpan(text: after),
                      ],
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(12.0714, height: 18.1071, color: c.fg2),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.only(top: 2 * px),
                  child: widget.locatingAt == index
                      ? Semantics(
                          label: '正在定位',
                          child: Spinner(size: 12 * px, color: c.mutedFg),
                        )
                      : Text(hit.at == null ? '' : clock(hit.at!), style: meta),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Enter：字改過了（或還沒送出、或全部记录尚未有可跳轉結果）先搜，不然往更早的一處；Shift+Enter 往更新的一處。
  void _enter({bool back = false}) {
    if (_searching) return;
    if (_sent != _text || _text.isEmpty || (widget.all && !widget.canMove)) {
      _submit();
    } else {
      widget.onMove(back ? -1 : 1);
    }
    widget.focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final touch = UiScale.touchOf(context);
    // 固定像素的（內距、圖示）在電腦上照 desktopPx 換算；跟著 --u 的（高度、字級）照寫。
    final px = touch ? 1.0 : desktopPx;
    final focused = widget.focus.hasFocus;
    final field = TapText.sans(13, height: 18, color: c.fg);
    final btnSize = touch ? 36.0 : 28 * desktopPx;
    // 按鈕各自成一個節點、帶點擊（不併進外層；網頁版的語意層照它點），觸控熱區擴至 36×36。
    Widget icon(TapIcon icon, double size, String label, VoidCallback? onTap) => TouchHitPad(
      minWidth: touch ? 36 : 0,
      minHeight: touch ? 36 : 0,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusSm * 7 / 8 * px,
        unit: px,
        child: Semantics(
          container: true,
          button: true,
          enabled: onTap != null,
          label: label,
          onTap: onTap,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Opacity(
              opacity: onTap == null ? 0.4 : 1,
              child: SizedBox.square(
                dimension: btnSize,
                child: Center(
                  child: TapIconView(icon, size: size * px, color: onTap == null ? c.mutedFg : c.fg2),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final row = AnimatedContainer(
      duration: TapMotion.fast,
      height: touch ? 40 : 36 * 13 / 14,
      padding: EdgeInsets.fromLTRB(11 * px, 0, 3 * px, 0),
      decoration: BoxDecoration(
        color: c.panelBg,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd),
        border: Border.all(
          color: focused ? mix(c.brand, dark ? 0.50 : 0.45, c.borderStrong, space: MixSpace.oklab) : c.borderStrong,
          width: px,
        ),
        boxShadow: focused ? [BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * px)] : null,
      ),
      child: Row(
        spacing: 2 * px,
        children: [
          Padding(
            padding: EdgeInsets.only(right: 6 * px),
            child: _searching
                ? Spinner(size: 14 * px, color: c.brand)
                : TapIconView(TapIcon.search, size: 15 * px, color: focused ? c.brand : c.mutedFg),
          ),
          Expanded(
            child: Focus(
              // Shift+Enter 往更新的一處（輸入框自己的 Enter 是送出）；Esc 關閉。輸入法組字時不攔。
              onKeyEvent: (node, event) {
                if (event is! KeyDownEvent || _composing) return KeyEventResult.ignored;
                if (event.logicalKey == LogicalKeyboardKey.escape) {
                  widget.onClose();
                  return KeyEventResult.handled;
                }
                if (event.logicalKey == LogicalKeyboardKey.enter && HardwareKeyboard.instance.isShiftPressed) {
                  _enter(back: true);
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: MergeSemantics(
                child: Semantics(
                  label: '搜索对话',
                  child: CupertinoTextField(
                    cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                    controller: widget.controller,
                    focusNode: widget.focus,
                    decoration: null,
                    padding: EdgeInsets.zero,
                    style: field,
                    placeholder: widget.all ? '搜索全部记录' : '搜索对话',
                    placeholderStyle: field.copyWith(color: c.mutedFg),
                    cursorColor: c.brand,
                    autocorrect: false,
                    enableSuggestions: platformEnableSuggestions(),
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => _enter(),
                  ),
                ),
              ),
            ),
          ),
          if (widget.count.isNotEmpty)
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 6 * px),
              child: Semantics(
                liveRegion: true,
                child: Text(
                  widget.count,
                  style: TapText.sans(
                    11.1429,
                    color: c.mutedFg,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
            ),
          icon(TapIcon.chevronUp, 17, '更早的一处', widget.canMove ? () => widget.onMove(1) : null),
          icon(TapIcon.chevronDown, 17, '更新的一处', widget.canMove ? () => widget.onMove(-1) : null),
          Container(
            width: 1,
            height: 16 * px,
            margin: EdgeInsets.symmetric(horizontal: (touch ? 6 : 4) * px),
            color: c.border,
          ),
          icon(TapIcon.x, 16, '关闭搜索', widget.onClose),
        ],
      ),
    );
    final note = widget.note;
    final olderLabel = widget.remote
        ? '在全部记录中搜索'
        : widget.loadingOlder
        ? '正在加载…'
        : '加载更早的记录';
    final small = TapText.sans(11.1429, color: c.mutedFg);
    return RouteBackScope(
      active: true,
      onPop: widget.onClose,
      child: Container(
        width: double.infinity,
        padding: touch
            ? const EdgeInsets.symmetric(horizontal: 10, vertical: 6)
            : EdgeInsets.symmetric(horizontal: 18 * px, vertical: 8 * px),
        decoration: BoxDecoration(
          color: c.bg,
          border: Border(bottom: BorderSide(color: c.border)),
        ),
        child: LayoutBuilder(
          builder: (context, box) => Center(
            child: ConstrainedBox(
              // 對話欄寬（--column）：min(100%, max(760, 會話寬的 78%), 1180)，照網頁端的 CSS 像素算再換回來。
              constraints: BoxConstraints(maxWidth: _column(box.maxWidth / px, touch ? 20 : 36) * px),
              // 點搜尋列上的按鈕不讓輸入框失去焦點（電腦上點了輸入框以外的地方會失焦；網頁端是按下時 preventDefault）。
              child: TextFieldTapRegion(
                child: Semantics(
                  container: true,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      row,
                      if (widget.remote) _scopeRow(c, touch, px),
                      if (widget.all && widget.found != null) _results(c, px),
                      // 還有更早的紀錄沒讀進來（`.chat-find-note`）：一行小字，旁邊接著讀。
                      if (note != null)
                        Padding(
                          padding: EdgeInsets.fromLTRB(2 * px, 4 * px, 2 * px, 0),
                          child: Row(
                            spacing: 4 * px,
                            children: [
                              Text(note, style: small),
                              // 有「全部记录」時改去那裡搜；沒有時接著讀更早的紀錄。
                              Semantics(
                                container: true,
                                button: true,
                                enabled: widget.remote || !widget.loadingOlder,
                                onTap: widget.remote
                                    ? () => _scope(true)
                                    : (widget.loadingOlder ? null : widget.onOlder),
                                label: olderLabel,
                                excludeSemantics: true,
                                // `.chat-find-note .text-button`：按著時品牌色薄染的底（`.text-button:active`），讀取中按不下。
                                child: PressFill(
                                  onTap: widget.remote
                                      ? () => _scope(true)
                                      : (widget.loadingOlder ? null : widget.onOlder),
                                  child: Container(
                                    constraints: const BoxConstraints(minHeight: 26 * 13 / 14),
                                    padding: EdgeInsets.symmetric(horizontal: 6 * px),
                                    alignment: Alignment.center,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      spacing: 4,
                                      children: [
                                        if (!widget.remote && widget.loadingOlder)
                                          Spinner(size: 13 * px, color: c.brand),
                                        Text(olderLabel, style: small.copyWith(color: c.brand)),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 對話欄寬（CSS 像素）：[inner] 是搜尋列內距以內的寬，[pad] 是左右內距加起來（會話寬 = inner + pad）。
double _column(double inner, double pad) => math.min(inner, math.min(math.max(760.0, (inner + pad) * 0.78), 1180.0));

/// 打開搜尋的圓鈕（`.chat-find-open`）：浮在對話右上角，半透明、毛玻璃；捲動中淡出，不擋內容。
class ChatSearchButton extends StatelessWidget {
  const ChatSearchButton({super.key, required this.hidden, required this.onTap, this.scrolling});

  final bool hidden;
  final VoidCallback onTap;

  /// 對話正在捲動（含滾輪與慣性尾段）：非毛玻璃主題在捲動期間略過即時高斯模糊，避免每幀離屏紋理拷貝。
  final ValueListenable<bool>? scrolling;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final size = 32 * px;
    Widget buildButton(BuildContext context, PartStyle part, bool moving) {
      final shadows = TapTheme.of(context).shadows;
      if (part.isEmpty) {
        final keepBlur = panelGlass(context) || !moving;
        final inner = Container(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: c.panelBg.withValues(alpha: keepBlur ? 0.85 : 0.95),
            border: Border.all(color: c.border, width: px),
          ),
          alignment: Alignment.center,
          child: TapIconView(TapIcon.search, size: 16 * px, color: c.mutedFg),
        );
        return Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            boxShadow: shadows.shadowFloat,
          ).withInset(shadows.floatInset),
          child: ClipOval(
            child: keepBlur ? BackdropFilter(filter: ImageFilter.blur(sigmaX: 5, sigmaY: 5), child: inner) : inner,
          ),
        );
      }
      final rawBackdrop = part['backdrop-filter'];
      final customBackdrop = rawBackdrop == null ? null : ThemeBackdrop.parse(rawBackdrop);
      final explicitNone = rawBackdrop != null && rawBackdrop.trim().toLowerCase() == 'none';
      final keepBlur = !explicitNone && (customBackdrop != null || panelGlass(context) || !moving);
      final bgAlpha = keepBlur ? 0.85 : 0.95;
      final surface = PartSurface(
        part,
        color: c.panelBg.withValues(alpha: bgAlpha),
        border: Border.all(color: c.border, width: px),
        shape: BoxShape.circle,
        shadows: shadows.shadowFloat,
        inset: shadows.floatInset,
        current: c.mutedFg,
        scale: px,
        box: Size.square(size),
      );
      final radius = surface.radius ?? BorderRadius.circular(size / 2);
      final inner = Container(
        decoration: PartSurface(
          part,
          color: c.panelBg.withValues(alpha: bgAlpha),
          border: Border.all(color: c.border, width: px),
          radius: radius,
          current: c.mutedFg,
          scale: px,
          inset: shadows.floatInset,
        ).decoration(context),
        alignment: Alignment.center,
        child: TapIconView(
          TapIcon.search,
          size: 16 * px,
          color: part.textColor(inherited: c.mutedFg) ?? c.mutedFg,
        ),
      );
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(borderRadius: radius, boxShadow: surface.shadows),
        child: ClipRRect(
          borderRadius: radius,
          child: customBackdrop != null
              ? PanelBackdrop(filter: customBackdrop, borderRadius: radius, child: inner)
              : keepBlur
              ? BackdropFilter(filter: ImageFilter.blur(sigmaX: 5, sigmaY: 5), child: inner)
              : inner,
        ),
      );
    }

    return IgnorePointer(
      ignoring: hidden,
      child: AnimatedOpacity(
        opacity: hidden ? 0 : 1,
        duration: TapMotion.normal,
        // 自成一個節點：不然名稱併進外層（對話區點了收起鍵盤的那一層），整個對話區都叫「搜索对话」。
        child: TouchHitPad(
          minWidth: touch ? 40 : 0,
          minHeight: touch ? 40 : 0,
          child: FocusTap(
            onTap: onTap,
            enabled: !hidden,
            radius: size / 2,
            unit: px,
            child: Semantics(
              container: true,
              button: true,
              label: '搜索对话',
              onTap: onTap,
              excludeSemantics: true,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onTap,
                // 主題的掛勾樣式（`[data-part="float-button"]`）：圓角（主題改成方的時候外面的陰影、毛玻璃跟著）、底、框、圖示的顏色。
                child: ThemePart(
                  part: 'float-button',
                  builder: (context, part) {
                    final motion = scrolling;
                    if (motion == null) return buildButton(context, part, false);
                    return ValueListenableBuilder<bool>(
                      valueListenable: motion,
                      builder: (context, moving, _) => buildButton(context, part, moving),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
