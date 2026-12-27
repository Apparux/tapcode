// 電腦上中間欄頂端的會話標籤（參考 codeg 與瀏覽器）。對應 web/src/TabBar.tsx 與 tabbar.css；數字照網頁端在 1280×860 量的
// （app/tool/spec/measure.mjs 的 desk 情境加 TABS）：
// - 一般的樣子：標籤只有一行標題，寬度照字的長短（放不下時一起縮小），沒有底也沒有框；目前的標籤是頁面往上突出的一塊，由外框
//   的那條線圍出來（ui/notch_frame.dart）。它在做什麼寫在會話欄與滑鼠停著的說明裡，標籤上只留 CLI 圖示與狀態點。
// - 主題自己畫會話欄或標籤列時照下面的樣子：
// - 灰底軌道裡一顆顆圓角標籤（34 高、圓角 9、隔 2；一般的 200 寬、放不下時縮到 148，一組方案的 264、最少 160，再放不下就
//   左右捲，哪一邊還有標籤那一邊淡出 28），作用中的那顆浮起來（頁面底色、細框、淡陰影），換標籤時那塊底色從舊位置滑到
//   新位置（240ms）。相鄰兩個沒選中的標籤之間一條細線；滑過的是淡淡的 --fg。
// - 標籤上 CLI 圖示與狀態點跟會話欄一樣，標題底下寫它在做什麼（看著的那一個前面再寫項目）；有新回复時右邊一個圓點，
//   滑過換成關閉鈕。X 與中鍵一律只關標籤（會話繼續運行）；結束會話保留在右鍵選單。
// - 同一組方案（logic/tabs.dart 的 tabEntries）開著的收成一個標籤：組名加一排「统」、A、B、C，點一個字母看那個方案
//   （還沒打開的就打開）；關閉、拖動、右鍵都是整組。
// - 拖動排序（只認滑鼠，移出 5 才算拖）：被越過的標籤讓位（160ms），放開時才換順序；右鍵選單：关闭标签（继续运行）、
//   关闭其他标签、关闭右侧标签、结束会话…。
// - 新会话頁（還沒送出第一句話）是最後固定的「新会话」標籤；「+」新建会话緊接在最後一個標籤後面（放不下時在最右）。
// - 滑鼠停著的說明（網頁端的 `title`）：停住 1.5 秒在游標下面浮出（ui/title_tip.dart，照 macOS 的系統提示），也放在無障礙說明裡。
// 跟網頁端的差別：預覽標籤（斜體、雙擊固定）網頁端已經不再產生（tabs.ts 只讀得懂以前存的），這裡不畫。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/models.dart' show Session;
import '../logic/agent_kinds.dart' show agentNameOf, hasTranscript;
import '../logic/format.dart';
import '../logic/plans.dart' show groupTitle;
import '../logic/seen.dart';
import '../logic/tabs.dart';
import '../logic/title.dart';
import '../platform/window_chrome.dart';
import '../theme/theme.dart';
import '../ui/agent_icon.dart';
import '../ui/context_menu.dart';
import '../ui/controls.dart' show mix;
import '../ui/glyph.dart';
import '../ui/harness_theme.dart';
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/menu_focus.dart' show FocusRingPainter;
import '../ui/notch_frame.dart';
import '../ui/state_mark.dart';
import '../ui/pixel_seam.dart';
import '../ui/theme_part.dart';
import '../ui/title_tip.dart';
import '../ui/ui_scale.dart';
import 'tab_overview.dart' show TabOverviewButton, TabOverviewScope;

/// 新会话頁開著時固定在最後的那個標籤：看著它時是作用中的標籤；關掉時清掉寫到一半的字。
typedef DraftTab = ({bool active, VoidCallback onClose});

/// 標籤列那一行（`.tabbar`）：46 高、--surface 的底、底下一條線；右邊可以接會話頂欄的按鈕（topbar.dart）。
class TabRow extends StatelessWidget {
  const TabRow({super.key, required this.tabs, this.trailing = const []});

  final Widget tabs;
  final List<Widget> trailing;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final leftInset = MainTopBarInset.of(context);
    // 主題的掛勾樣式：標籤那一段是 `[data-part="tabbar"]`，右邊併進來的會話頂欄是 `[data-part="topbar"]`（網頁端是兩個元素，
    // 各自的底與底線）。主題都沒寫到時照原本一整條畫。
    return ThemePart(
      part: 'tabbar',
      effects: false,
      builder: (context, tabbar) => ThemePart(
        part: 'topbar',
        effects: false,
        builder: (context, topbar) {
          if (tabbar.isEmpty && topbar.isEmpty) {
            // 底下一條 1 的線：對齊實體像素畫（ui/pixel_seam.dart），不佔版面（原本是 foregroundDecoration）。底與線由外框畫時
            // （ui/notch_frame.dart）這裡是透明的。
            final framed = NotchScope.of(context) != null;
            const clear = Color(0x00000000);
            return PixelSeams(
              border: Border(
                bottom: BorderSide(color: framed ? clear : c.border, width: px),
              ),
              child: Container(
                height: 46 * px,
                color: framed ? clear : c.surface,
                child: WindowDragStack(
                  child: Row(
                    children: [
                      if (leftInset > 0) SizedBox(width: leftInset),
                      Expanded(child: tabs),
                      ...trailing,
                    ],
                  ),
                ),
              ),
            );
          }
          // 兩段各自的底：核心是 --surface 的底、底下一條 1 的線（`box-shadow: inset 0 -1px 0 var(--border)`）。
          Decoration section(PartStyle part) => PartSurface(
            part,
            color: c.surface,
            inset: [BoxShadow(color: c.border, offset: Offset(0, -px))],
            current: c.fg,
            scale: px,
          ).decoration(context);
          return SizedBox(
            height: 46 * px,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: DecoratedBox(
                    decoration: section(tabbar),
                    child: WindowDragStack(
                      child: leftInset > 0
                          ? Row(
                              children: [
                                SizedBox(width: leftInset),
                                Expanded(child: tabs),
                              ],
                            )
                          : tabs,
                    ),
                  ),
                ),
                if (trailing.isNotEmpty)
                  DecoratedBox(
                    decoration: section(topbar),
                    child: WindowDragStack(
                      child: Row(mainAxisSize: MainAxisSize.min, children: trailing),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class SessionTabs extends StatefulWidget {
  const SessionTabs({
    super.key,
    required this.sessions,
    required this.everyone,
    required this.placeOf,
    required this.activeId,
    required this.onSelect,
    required this.onClose,
    required this.onEnd,
    required this.onKeepOnly,
    required this.onMove,
    required this.onNew,
    this.draft,
    this.titleOf,
    this.browse,
    this.onLocate,
    this.onPin,
    this.onRename,
    this.onCompare,
    this.onPrefetch,
    this.liveIds = const {},
  });

  /// 開著標籤的會話（照標籤的順序）。
  final List<Session> sessions;

  /// 標籤上寫的名稱另外給（團隊的統籌會話寫團隊名稱）；回傳 null 照會話的標題。
  final String? Function(Session session)? titleOf;

  /// 在會話欄按住記號翻看到哪一個（pages/row_browse.dart）：用外框時標籤的突出跟著移到它的標籤；它沒開著標籤時沒有突出。
  final ValueListenable<String?>? browse;

  /// 右鍵「在侧栏中定位」。
  final ValueChanged<Session>? onLocate;

  /// 右鍵「置顶」／「取消置顶」。
  final ValueChanged<Session>? onPin;

  /// 右鍵「重命名」。
  final ValueChanged<Session>? onRename;

  /// 右鍵「比较方案」。
  final void Function(Session session, String group)? onCompare;

  /// 滑鼠懸停滿 80ms、主鍵按下或觸控確定點擊時預取該會話最新對話紀錄。
  final ValueChanged<Session>? onPrefetch;

  /// 已掛載並持續接收即時更新的會話 ID（預取時略過）。
  final Set<String> liveIds;

  /// 全部的會話：同一組方案的標籤上也列出還沒打開的方案。
  final List<Session> everyone;

  /// 會話在哪裡（其他伺服器的寫「那台 · 項目」）：看著的標籤底下寫它。
  final String? Function(Session session) placeOf;
  final String? activeId;
  final ValueChanged<String> onSelect;

  /// 關掉這幾個標籤（一個會話，或一組方案）。
  final ValueChanged<List<String>> onClose;

  /// 結束這些會話（還在跑的）並關掉它們的標籤：右鍵選單的「结束会话…」，會先確認。
  final Future<void> Function(List<String> ids) onEnd;

  /// 只留下這幾個標籤；正在看的被關掉時改看 `focus`。
  final void Function(List<String> ids, String focus) onKeepOnly;

  /// 把這幾個標籤（一組方案是一起的）移到第 `index` 個位置。
  final void Function(List<String> ids, int index) onMove;
  final VoidCallback onNew;
  final DraftTab? draft;

  @override
  State<SessionTabs> createState() => _SessionTabsState();
}

/// 拖動中的標籤：拖的是第幾項、哪一根指標、開始時的 x 與每個標籤的左右緣，移出 5 了沒有、跟著移了多少、排到第幾個。
class _Drag {
  _Drag({required this.key, required this.index, required this.pointer, required this.x, required this.rects});

  final String key;
  final int index;
  final int pointer;
  final double x;
  final List<({double left, double right})> rects;
  var moved = false;
  var dx = 0.0;
  var target = 0;
}

class _SessionTabsState extends State<SessionTabs> {
  final _scroll = ScrollController();
  final _focus = <String, FocusNode>{};
  Timer? _clock;
  var _now = DateTime.now().millisecondsSinceEpoch;
  String? _hover;
  _Drag? _drag;

  /// 按下時的指標（還沒移出 5 的也算）：放開時沒拖過就是點選。
  int? _down;

  /// 放開後標籤換到新位置的那一刻不要動畫（不然讓過位的標籤會先跳開再滑回來）。
  var _settling = false;

  /// 上一次捲進看得到的地方的是哪一個會話、那時開著幾個標籤（換了才再捲）。
  String? _shown;
  int _shownCount = -1;

  @override
  void initState() {
    super.initState();
    PaintingBinding.instance.systemFonts.addListener(_fontsChanged);
    widget.browse?.addListener(_browsed);
    // 標題底下那一句（工作中幾分鐘）跟著時鐘變：每秒看一次，變了才重畫（網頁端的 useClock）。
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final before = _statusKey(_now);
      if (_statusKey(now) != before) setState(() => _now = now);
      _now = now;
    });
  }

  static const _hoverPrefetchDelay = Duration(milliseconds: 80);
  Timer? _prefetchTimer;
  String? _prefetchTargetId;

  bool _canPrefetch(Session? session) =>
      widget.onPrefetch != null &&
      session != null &&
      session.id != widget.activeId &&
      !widget.liveIds.contains(session.id) &&
      hasTranscript(session.agent);

  void _cancelHoverPrefetch([String? sessionId]) {
    if (sessionId != null && _prefetchTargetId != sessionId) return;
    _prefetchTimer?.cancel();
    _prefetchTimer = null;
    _prefetchTargetId = null;
  }

  void _prefetchNow(Session? session) {
    if (!_canPrefetch(session)) return;
    _cancelHoverPrefetch(session!.id);
    widget.onPrefetch?.call(session);
  }

  void _scheduleHoverPrefetch(Session? session) {
    if (!_canPrefetch(session)) return;
    final target = session!;
    if (_prefetchTargetId == target.id && _prefetchTimer?.isActive == true) return;
    _cancelHoverPrefetch();
    _prefetchTargetId = target.id;
    _prefetchTimer = Timer(_hoverPrefetchDelay, () {
      _prefetchTimer = null;
      _prefetchTargetId = null;
      if (!mounted) return;
      _prefetchNow(target);
    });
  }

  @override
  void dispose() {
    _cancelHoverPrefetch();
    _clock?.cancel();
    PaintingBinding.instance.systemFonts.removeListener(_fontsChanged);
    widget.browse?.removeListener(_browsed);
    _scroll.dispose();
    for (final node in _focus.values) {
      node.dispose();
    }
    super.dispose();
  }

  /// 標題的寬（照目前的標籤那麼粗量，換標籤時寬度不變）；字型載好、換字體時重新量。
  final _ruled = <String, double>{};
  TextStyle? _ruler;

  double _widthOf(String title) {
    final style = _tabTitle(active: true, framed: true);
    if (style != _ruler) {
      _ruler = style;
      _ruled.clear();
    }
    if (_ruled.length > 200) _ruled.clear();
    return _ruled[title] ??= () {
      final painter = TextPainter(
        text: TextSpan(text: title, style: style),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      final width = painter.width;
      painter.dispose();
      return width;
    }();
  }

  @override
  void didUpdateWidget(SessionTabs old) {
    super.didUpdateWidget(old);
    if (old.browse == widget.browse) return;
    old.browse?.removeListener(_browsed);
    widget.browse?.addListener(_browsed);
  }

  void _browsed() {
    if (mounted) setState(() {});
  }

  void _fontsChanged() {
    if (mounted) setState(_ruled.clear);
  }

  /// 用外框時一個標籤的寬：左 11、狀態記號 12、隔 6、標題、右邊留給關閉鈕的 26；一組方案再加上那一排字母。
  ({double basis, double min}) _fit(TabEntry entry) {
    final plans = entry.plans;
    if (plans == null) {
      final session = entry.members.first;
      final title = widget.titleOf?.call(session) ?? displayTitle(session);
      return _fitTitle(title, active: session.id == widget.activeId);
    }
    final lead = entry.lead;
    final letters = plans.length * 22.0 + (lead == null ? 0 : 24);
    final text = _widthOf(groupTitle(plans, lead)) / _px;
    return (basis: math.min(280, 56 + text.ceilToDouble() + letters), min: 84 + letters);
  }

  ({double basis, double min}) _fitTitle(String title, {required bool active}) {
    final basis = (56 + (_widthOf(title) / _px).ceilToDouble()).clamp(84.0, 232.0);
    // 放不下時先縮別的，目前這一個照原本的寬（標題看得完整）。
    return (basis: basis, min: active ? basis : math.min(basis, 72));
  }

  String _statusKey(int now) => [
    for (final session in widget.sessions)
      '${sessionState(session, now).name}:${rowStatus(session, now, false)?.text ?? ''}',
  ].join('\n');

  double get _px => UiScale.touchOf(context) ? 1.0 : desktopPx;

  FocusNode _focusOf(String key) => _focus.putIfAbsent(key, () => FocusNode(debugLabel: 'tab:$key'));

  /// 結束這個標籤的會話：要確認的那一項（還在跑的有幾個寫在確認裡）；都結束了時是 null。危險操作，排在右鍵選單的最後一列。
  MenuEntry? _endEntry(List<Session> members) {
    final running = members.where((session) => session.status == 'running').length;
    if (running == 0) return null;
    final ids = [for (final session in members) session.id];
    final group = members.length > 1;
    return MenuEntry(
      id: 'end',
      label: group ? '结束这组方案…' : '结束会话…',
      icon: TapIcon.power,
      separated: true,
      danger: MenuDanger(
        confirm: group ? '结束这组方案的 $running 个会话？CLI 进程会立即终止，保留的输出仍可查看。' : '结束会话？CLI 进程会立即终止，保留的输出仍可查看。',
        action: '结束会话',
      ),
      run: () => widget.onEnd(ids),
    );
  }

  List<MenuEntry> _menuEntries(List<TabEntry> entries, int index) {
    final entry = entries[index];
    final ids = [for (final session in entry.members) session.id];
    final active = widget.activeId;
    final focus = active != null && ids.contains(active) ? active : ids.first;
    final plans = entry.plans;
    final primary = entry.members.where((s) => s.id == focus).firstOrNull ?? entry.members.first;
    final pinned = (primary.pinnedAt ?? 0) != 0;
    final compareId = primary.compare?.id;
    final items = <MenuEntry>[
      if (widget.onLocate != null)
        MenuEntry(id: 'locate', label: '在侧栏中定位', icon: TapIcon.locateFixed, run: () => widget.onLocate!(primary)),
      if (plans == null && widget.onPin != null)
        MenuEntry(
          id: 'pin',
          label: pinned ? '取消置顶' : '置顶',
          icon: pinned ? TapIcon.pinOff : TapIcon.pin,
          run: () => widget.onPin!(primary),
        ),
      if (plans == null && widget.onRename != null)
        MenuEntry(id: 'rename', label: '重命名', icon: TapIcon.pencilLine, run: () => widget.onRename!(primary)),
      if (compareId != null && compareId.isNotEmpty && widget.onCompare != null)
        MenuEntry(
          id: 'compare',
          label: '比较方案',
          icon: TapIcon.columns3,
          run: () => widget.onCompare!(primary, compareId),
        ),
      MenuEntry(
        id: 'close',
        label: plans != null ? '关闭这组方案的标签（继续运行）' : '关闭标签（继续运行）',
        icon: TapIcon.x,
        separated: widget.onLocate != null || widget.onPin != null || widget.onRename != null,
        run: () => widget.onClose(ids),
      ),
    ];
    // 一組方案：結束整組（統籌與 A、B、C，沒開標籤的也算）。
    final end = _endEntry(plans != null ? [?entry.lead, ...plans] : entry.members);
    if (end != null) items.add(end);
    if (entries.length > 1) {
      items.add(
        MenuEntry(id: 'others', label: '关闭其他标签', icon: TapIcon.listX, run: () => widget.onKeepOnly(ids, focus)),
      );
    }
    if (index < entries.length - 1) {
      items.add(
        MenuEntry(
          id: 'right',
          label: '关闭右侧标签',
          icon: TapIcon.arrowRightToLine,
          run: () => widget.onKeepOnly([
            for (final item in entries.take(index + 1))
              for (final session in item.members) session.id,
          ], focus),
        ),
      );
    }
    return items;
  }

  void _menu(List<TabEntry> entries, int index, Offset global) {
    final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final at = overlay.globalToLocal(global);
    showContextMenu(context, x: at.dx, y: at.dy, items: _menuEntries(entries, index));
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 拖動排序（TabBar.tsx 的 start、move、end）。

  void _start(PointerDownEvent event, String key, int index, List<({double left, double right})> rects) {
    _down = event.pointer;
    // 只有滑鼠能拖（觸控是捲動標籤列）。
    if (event.kind == PointerDeviceKind.touch || event.buttons != kPrimaryButton) return;
    _drag = _Drag(key: key, index: index, pointer: event.pointer, x: event.position.dx, rects: rects);
  }

  void _move(PointerMoveEvent event) {
    final drag = _drag;
    if (drag == null || event.pointer != drag.pointer) return;
    // 指標的移動照畫面上的距離算，換成網頁端的 CSS 像素（電腦上整個畫面放大 14/13）。
    final raw = (event.position.dx - drag.x) / _scale / _px;
    if (!drag.moved && raw.abs() < 5) return;
    final step = tabDrag(drag.rects, drag.index, raw);
    setState(() {
      drag
        ..moved = true
        ..dx = step.dx
        ..target = step.target;
    });
  }

  /// 畫面上一個邏輯像素是標籤列裡的多少（UiScale 的放大）。
  double get _scale {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return 1;
    final corner = box.localToGlobal(const Offset(100, 0)) - box.localToGlobal(Offset.zero);
    return corner.dx / 100;
  }

  void _end(PointerEvent event, List<TabEntry> entries) {
    final drag = _drag;
    if (drag == null || event.pointer != drag.pointer) return;
    _drag = null;
    if (!drag.moved) {
      setState(() {});
      return;
    }
    _down = null;
    setState(() => _settling = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _settling = false);
    });
    if (drag.target != drag.index && drag.index < entries.length) {
      // 拖的是第幾項（一組方案算一項）：換成標籤清單裡的位置，整組一起移。
      final moving = entries[drag.index];
      widget.onMove([for (final session in moving.members) session.id], tabMoveIndex(entries, drag.index, drag.target));
    }
  }

  /// 拖動中其他標籤讓位：被越過的往反方向挪一個標籤寬。
  double _offset(int at) {
    final drag = _drag;
    if (drag == null || !drag.moved) return 0;
    return tabShift(drag.rects, drag.index, drag.target, drag.dx, at);
  }

  /// 鍵盤：← → 換到相鄰的標籤（繞回另一頭），Home、End 到頭尾，Delete 關掉標籤（會話繼續運行）。
  KeyEventResult _key(KeyEvent event, List<String> keys, String key, List<String> ids) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final at = keys.indexOf(key);
    final next = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowLeft => (at - 1 + keys.length) % keys.length,
      LogicalKeyboardKey.arrowRight => (at + 1) % keys.length,
      LogicalKeyboardKey.home => 0,
      LogicalKeyboardKey.end => keys.length - 1,
      _ => null,
    };
    if (next != null) {
      _focusOf(keys[next]).requestFocus();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.delete && ids.isNotEmpty) {
      widget.onClose(ids);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 換到別的會話時，把它的標籤捲進看得到的地方（網頁端 scrollIntoView 的 nearest）。
  void _reveal(double left, double right) {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    final view = position.viewportDimension;
    var offset = position.pixels;
    if (left < offset) {
      offset = left;
    } else if (right > offset + view) {
      offset = right - view;
    }
    offset = offset.clamp(0.0, position.maxScrollExtent);
    if (offset != position.pixels) _scroll.jumpTo(offset);
  }

  /// 滑鼠滾輪上下滾也能左右捲動標籤。
  void _wheel(PointerSignalEvent event) {
    _cancelHoverPrefetch();
    if (event is! PointerScrollEvent || !_scroll.hasClients) return;
    final delta = event.scrollDelta;
    if (delta.dy.abs() <= delta.dx.abs()) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (event) {
      final position = _scroll.position;
      _scroll.jumpTo(
        (position.pixels + (event as PointerScrollEvent).scrollDelta.dy / _scale).clamp(0.0, position.maxScrollExtent),
      );
    });
  }

  /// 滑過哪一個標籤（細線、底色、關閉鈕照它）。拖動中只算拖著的那一個（網頁端拖的標籤拿著指標）。
  void _hovered(String key, bool inside) {
    final drag = _drag;
    if (drag != null && drag.moved && key != drag.key) return;
    final next = inside ? key : (_hover == key ? null : _hover);
    if (next != _hover) setState(() => _hover = next);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px;
    final tone = NotchScope.of(context);
    final framed = tone != null;
    final entries = tabEntries(widget.sessions, widget.everyone, widget.activeId);
    final draft = widget.draft;
    final keys = [for (final entry in entries) entry.key, if (draft != null) '__draft'];
    for (final key in [..._focus.keys]) {
      if (!keys.contains(key)) _focus.remove(key)?.dispose();
    }
    return SizedBox(
      height: 46 * px,
      child: Row(
        children: [
          // 標籤那一段只有標籤排起來那麼寬（`.tabbar-list` 不撐滿），「+」緊接在最後一個標籤後面；放不下時這一段撐到
          // 「+」左邊為止、左右捲，「+」照舊在最右。
          Flexible(
            child: LayoutBuilder(
              builder: (context, box) {
                // 這一段左右留 8，標籤之間隔 2：照 CSS 的 flex 分寬度，放不下時左右捲。用外框時左邊留 16：頁面左上角的圓角與
                // 目前標籤的內圓角各佔一半。
                final start = framed ? 16.0 : 8.0;
                final room = math.max(0.0, box.maxWidth / px - start - 8);
                final widths = tabWidths(
                  [
                    for (final entry in entries)
                      framed
                          ? _fit(entry)
                          : entry.plans != null
                          ? (basis: plansBasis, min: plansMin)
                          : (basis: tabBasis, min: tabMin),
                    if (draft != null) framed ? _fitTitle('新会话', active: draft.active) : (basis: tabBasis, min: tabMin),
                  ],
                  room,
                  2,
                );
                final lefts = <double>[];
                var x = start;
                for (final width in widths) {
                  lefts.add(x);
                  x += width + 2;
                }
                // 標籤排起來的寬（左邊留 [start]、右邊留 8，標籤之間隔 2；沒有標籤時只有兩邊的 8）。
                final content = widths.isEmpty ? start + 8 : x - 2 + 8;
                final rects = [
                  for (final (at, left) in lefts.indexed)
                    if (at < entries.length) (left: left, right: left + widths[at]),
                ];
                final activeAt = draft?.active == true
                    ? entries.length
                    : entries.indexWhere((entry) => entry.members.any((session) => session.id == widget.activeId));
                // 翻看時畫成選中的那一個；標籤的寬與捲動位置照舊，放開才真的換。
                final browsing = framed ? widget.browse?.value : null;
                final shownAt = browsing == null
                    ? activeAt
                    : entries.indexWhere((entry) => entry.members.any((session) => session.id == browsing));
                // 換到別的會話（或開著的標籤數變了）：畫好之後把它的標籤捲進看得到的地方。
                if (activeAt >= 0 && (widget.activeId != _shown || widget.sessions.length != _shownCount)) {
                  _shown = widget.activeId;
                  _shownCount = widget.sessions.length;
                  final left = lefts[activeAt] * px;
                  final right = (lefts[activeAt] + widths[activeAt]) * px;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _reveal(left, right);
                  });
                }
                final dragging = _drag?.moved == true ? _drag : null;
                final tabs = <Widget>[];
                Widget? lifted;
                for (final (at, entry) in entries.indexed) {
                  final tab = _tab(
                    c,
                    entries,
                    at,
                    rects,
                    keys,
                    left: lefts[at],
                    width: widths[at],
                    previous: at > 0 ? entries[at - 1].key : null,
                    previousActive: at > 0 && at - 1 == activeAt,
                    active: at == shownAt,
                  );
                  // 拖動中的標籤自己浮起來，蓋在別的標籤上。
                  if (dragging?.key == entry.key) {
                    lifted = tab;
                  } else {
                    tabs.add(tab);
                  }
                }
                if (draft != null) {
                  tabs.add(
                    _draftTab(
                      c,
                      browsing == null ? draft : (active: false, onClose: draft.onClose),
                      keys,
                      left: lefts.last,
                      width: widths.last,
                      previous: entries.lastOrNull?.key,
                      previousActive: activeAt == entries.length - 1 && entries.isNotEmpty,
                    ),
                  );
                }
                final list = SizedBox(
                  width: content * px,
                  height: 46 * px,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      if (activeAt >= 0 && !framed)
                        _Indicator(left: lefts[activeAt] * px, width: widths[activeAt] * px, hidden: dragging != null),
                      ...tabs,
                      ?lifted,
                    ],
                  ),
                );
                return Listener(
                  onPointerSignal: _wheel,
                  child: _Fade(
                    scroll: _scroll,
                    content: content * px,
                    view: math.min(content * px, box.maxWidth),
                    px: px,
                    child: SingleChildScrollView(
                      controller: _scroll,
                      scrollDirection: Axis.horizontal,
                      physics: const ClampingScrollPhysics(),
                      child: list,
                    ),
                  ),
                );
              },
            ),
          ),
          SizedBox(width: 2 * px),
          _NewButton(onTap: widget.onNew),
          if (TabOverviewScope.maybeOf(context) != null) ...[SizedBox(width: 2 * px), const TabOverviewButton()],
          SizedBox(width: 8 * px),
        ],
      ),
    );
  }

  /// 一個標籤（一個會話，或一組方案）。[left]、[width] 是 CSS 像素。
  Widget _tab(
    TapColors c,
    List<TabEntry> entries,
    int at,
    List<({double left, double right})> rects,
    List<String> keys, {
    required double left,
    required double width,
    required String? previous,
    required bool previousActive,
    required bool active,
  }) {
    final px = _px;
    final entry = entries[at];
    final key = entry.key;
    final ids = [for (final session in entry.members) session.id];
    final dragging = _drag?.moved == true && _drag!.key == key;
    final hover = _hover == key;
    final framed = NotchScope.of(context) != null;
    // 相鄰兩個沒選中的標籤之間一條細線：浮起來的那一個、滑過的、拖著的兩邊不畫。用外框時不畫，標籤靠間距分開。
    final rule =
        !framed &&
        previous != null &&
        !active &&
        !previousActive &&
        !hover &&
        _hover != previous &&
        !dragging &&
        !(_drag?.moved == true && _drag!.key == previous);
    final plans = entry.plans;
    final Widget body;
    final String closeLabel;
    final String closeTip;
    final Session hoverTarget;
    var unread = false;
    if (plans != null) {
      final lead = entry.lead;
      final head = plans.firstOrNull ?? lead!;
      final title = groupTitle(plans, lead);
      final place = widget.placeOf(head);
      // 「统」是統籌的會話，排在 A、B、C 前面。
      final members = [?lead, ...plans];
      unread = members.any((session) => session.id != widget.activeId && (needsYou(session) || isUnread(session)));
      final running = members.any((session) => session.status == 'running');
      closeLabel = '关闭「$title」这组方案的标签';
      closeTip = running ? '关闭这组方案的标签（继续运行）' : '关闭标签';
      final current =
          entry.members.where((session) => session.id == widget.activeId).firstOrNull ?? entry.members.first;
      hoverTarget = current;
      body = Row(
        children: [
          Expanded(
            child: _TabMain(
              focus: _focusOf(key),
              traverse: active,
              label: title,
              hint: '${place != null ? '$title · $place' : title} · ${plans.length} 个方案',
              selected: active,
              onKey: (event) => _key(event, keys, key, ids),
              onDown: (event) => _start(event, key, at, rects),
              onPrefetchDown: () => _prefetchNow(current),
              onMove: _move,
              onUp: (event) => _end(event, entries),
              onCancel: (event) => _end(event, entries),
              onTap: () => widget.onSelect(current.id),
              onMenu: (global) => _menu(entries, at, global),
              onMiddle: () => widget.onClose(ids),
              pending: () => _down,
              icon: TapIconView(TapIcon.columns3, size: (framed ? 12 : 14) * px, color: framed ? c.fg2 : c.brand),
              titleWidth: framed ? _widthOf(title) : null,
              title: title,
              active: active,
              status: active && place != null ? (tone: RowTone.idle, text: place) : null,
            ),
          ),
          // 一排「统」、A、B、C（看著的那個用品牌色，還沒打開的淡一點，右下角是各自的狀態點）。
          Padding(
            padding: EdgeInsets.only(right: 2 * px),
            child: Row(
              spacing: 2 * px,
              children: [
                for (final plan in members)
                  _PlanLetter(
                    session: plan,
                    lead: plan.compare?.lead == true,
                    here: plan.id == widget.activeId,
                    opened: ids.contains(plan.id),
                    now: _now,
                    onTap: () => widget.onSelect(plan.id),
                    onPrefetchDown: () => _prefetchNow(plan),
                    onHoverEnter: () => _scheduleHoverPrefetch(plan),
                    onHoverExit: () => _cancelHoverPrefetch(plan.id),
                  ),
              ],
            ),
          ),
        ],
      );
    } else {
      final session = entry.members.first;
      hoverTarget = session;
      final title = widget.titleOf?.call(session) ?? displayTitle(session);
      unread = !active && isUnread(session);
      final place = widget.placeOf(session);
      final state = sessionState(session, _now);
      final mark = markOf(session, _now, unread: unread);
      // 團隊會話的位置開頭就是團隊名稱，跟標題一樣時不重複寫。
      final where = place != null && place.startsWith('$title · ') ? place.substring(title.length + 3) : place;
      closeLabel = '关闭「$title」的标签';
      closeTip = session.status == 'running' ? '关闭标签（继续运行）' : '关闭标签';
      body = _TabMain(
        focus: _focusOf(key),
        traverse: active,
        label: title,
        // 用外框時標籤只有一行標題，它在做什麼寫在這裡。
        hint:
            '${[title, ?where, if (framed) agentNameOf(session.agent)].join(' · ')} · '
            '${(framed ? rowStatus(session, _now, unread)?.text : null) ?? (unread ? '有新回复' : stateLabels[state])}',
        selected: active,
        onKey: (event) => _key(event, keys, key, ids),
        onDown: (event) => _start(event, key, at, rects),
        onPrefetchDown: () => _prefetchNow(session),
        onMove: _move,
        onUp: (event) => _end(event, entries),
        onCancel: (event) => _end(event, entries),
        onTap: () => widget.onSelect(session.id),
        onMenu: (global) => _menu(entries, at, global),
        onMiddle: () => widget.onClose(ids),
        pending: () => _down,
        // 用外框時標籤只有狀態與標題：是哪個 CLI 看會話欄與停著的說明。沒有狀態時那一格讓一半給標題（左右看起來對稱）；
        // 標籤縮窄時整格讓給標題。標籤的寬不隨狀態變，旁邊的不會跟著動。
        slot: !framed || mark != MarkKind.none ? null : (width < _fit(entry).basis - 0.5 ? 0 : 9),
        icon: framed
            ? StateMark(mark, size: 10 * px)
            : _AgentGlyph(
                session: session,
                state: GlyphState.values.byName(state.name),
                busy: isSessionBusy(session, _now),
              ),
        titleWidth: framed ? _widthOf(title) : null,
        title: title,
        active: active,
        // 標題底下寫它在做什麼（跟會話欄第二行同一句）：開著好幾個時不用切過去就知道哪個在等你。看著的那一個前面再寫項目。
        status: rowStatus(session, _now, unread, active ? place : null),
      );
    }
    // 一個會話的標籤照自己的 CLI 換色（網頁端 `.tab` 上的 data-harness；方案組的標籤沒有，照外面的）。
    return HarnessTheme(
      key: ValueKey(key),
      agent: plans == null ? entry.members.first.agent : null,
      child: _TabFrame(
        left: left * px,
        width: width * px,
        shift: _offset(at) * px,
        animate: !_settling && !dragging,
        active: active,
        hover: hover,
        dragging: dragging,
        rule: rule,
        unread: unread,
        onHover: (inside, {required mouse}) {
          _hovered(key, inside);
          if (mouse) {
            inside ? _scheduleHoverPrefetch(hoverTarget) : _cancelHoverPrefetch(hoverTarget.id);
          }
        },
        close: _CloseButton(label: closeLabel, tip: closeTip, shown: active || hover, onTap: () => widget.onClose(ids)),
        child: body,
      ),
    );
  }

  /// 最後固定的「新会话」：圖示換成筆（品牌色），沒有狀態點；點了打開新会话頁，X 關掉（寫到一半的字會清掉）。
  Widget _draftTab(
    TapColors c,
    DraftTab draft,
    List<String> keys, {
    required double left,
    required double width,
    required String? previous,
    required bool previousActive,
  }) {
    final px = _px;
    const key = '__draft';
    final hover = _hover == key;
    final rule = previous != null && !draft.active && !previousActive && !hover && _hover != previous;
    return _TabFrame(
      key: const ValueKey(key),
      left: left * px,
      width: width * px,
      shift: 0,
      animate: false,
      active: draft.active,
      hover: hover,
      dragging: false,
      rule: rule,
      unread: false,
      onHover: (inside, {required mouse}) => _hovered(key, inside),
      close: _CloseButton(label: '关闭新会话（写到一半的字会清掉）', tip: '关闭新会话', shown: draft.active || hover, onTap: draft.onClose),
      child: _TabMain(
        focus: _focusOf(key),
        traverse: draft.active,
        label: '新会话',
        hint: '新会话：选好 CLI 和项目，发出第一句话才开始',
        selected: draft.active,
        onKey: (event) => _key(event, keys, key, const []),
        onTap: widget.onNew,
        pending: () => null,
        icon: NotchScope.of(context) != null
            ? TapIconView(TapIcon.squarePen, size: 12 * px, color: c.fg2)
            : TapIconView(TapIcon.squarePen, size: 14 * px, color: c.brand),
        titleWidth: NotchScope.of(context) != null ? _widthOf('新会话') : null,
        title: '新会话',
        active: draft.active,
        status: null,
      ),
    );
  }
}

/// 作用中標籤底下那塊浮起來的底色：跟著作用中的標籤移動（240ms，第一次就位不動畫）；拖動時藏起來（150ms），放開後滑到
/// 新位置。
class _Indicator extends StatefulWidget {
  const _Indicator({required this.left, required this.width, required this.hidden});

  final double left;
  final double width;
  final bool hidden;

  @override
  State<_Indicator> createState() => _IndicatorState();
}

class _IndicatorState extends State<_Indicator> {
  var _ready = false;

  @override
  void initState() {
    super.initState();
    // 第一次就位不動畫：畫好下一格才開始跟著動。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _ready = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final duration = _ready ? const Duration(milliseconds: 240) : Duration.zero;
    return AnimatedPositioned(
      duration: duration,
      curve: tapEase,
      left: widget.left,
      width: widget.width,
      top: 6 * px,
      height: 34 * px,
      child: IgnorePointer(
        child: AnimatedOpacity(
          duration: _ready ? TapMotion.fast : Duration.zero,
          opacity: widget.hidden ? 0 : 1,
          // 主題的掛勾樣式（`[data-part="tab-indicator"]`）：底、圓角、陰影。
          child: ThemePart(
            part: 'tab-indicator',
            effects: false,
            builder: (context, part) {
              // 深色：--fg 8% 混進頁面底色，框是 --fg 的 10%。
              final color = theme.dark ? mix(c.fg, 0.08, c.bg) : c.bg;
              final radius = BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * px);
              final shadows = theme.dark
                  ? [
                      BoxShadow(color: c.fg.withValues(alpha: 0.1), spreadRadius: px),
                      BoxShadow(color: const Color(0x66000000), offset: Offset(0, px), blurRadius: 3 * px),
                    ]
                  : [
                      BoxShadow(color: c.border, spreadRadius: px),
                      BoxShadow(color: const Color(0x0f000000), offset: Offset(0, px), blurRadius: 2 * px),
                      BoxShadow(
                        color: const Color(0x14000000),
                        offset: Offset(0, 2 * px),
                        blurRadius: 6 * px,
                        spreadRadius: -2 * px,
                      ),
                    ];
              return DecoratedBox(
                decoration: part.isEmpty
                    ? BoxDecoration(color: color, borderRadius: radius, boxShadow: shadows)
                    : PartSurface(
                        part,
                        color: color,
                        radius: radius,
                        shadows: shadows,
                        current: c.fg,
                        scale: px,
                      ).decoration(context),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// 一個標籤的外框（`.tab`）：位置與寬度、拖動時讓位的平移（160ms）、滑過與拖著的底色、左邊的細線、新回复的圓點、
/// 右邊的關閉鈕。
class _TabFrame extends StatelessWidget {
  const _TabFrame({
    super.key,
    required this.left,
    required this.width,
    required this.shift,
    required this.animate,
    required this.active,
    required this.hover,
    required this.dragging,
    required this.rule,
    required this.unread,
    required this.onHover,
    required this.close,
    required this.child,
  });

  final double left;
  final double width;
  final double shift;
  final bool animate;
  final bool active;
  final bool hover;
  final bool dragging;
  final bool rule;
  final bool unread;
  final void Function(bool inside, {required bool mouse}) onHover;
  final Widget close;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final tone = NotchScope.of(context);
    if (tone != null) return _framed(c, px, tone);
    // 字色：作用中 --fg，滑過（拖著的也是滑過）--fg-2，其他 --muted-fg；底色：滑過淡淡的 --fg（5%），拖著作用中的那一個
    // 是頁面的底色。
    final color = active ? c.fg : (hover || dragging ? c.fg2 : c.mutedFg);
    final background = active ? (dragging ? c.bg : null) : (hover || dragging ? c.fg.withValues(alpha: 0.05) : null);
    return Positioned(
      left: left,
      top: 6 * px,
      width: width,
      height: 34 * px,
      child: _Shift(
        dx: shift,
        animate: animate,
        child: MouseRegion(
          onEnter: (event) => onHover(true, mouse: event.kind == PointerDeviceKind.mouse),
          onExit: (event) => onHover(false, mouse: event.kind == PointerDeviceKind.mouse),
          child: DefaultTextStyle.merge(
            style: TextStyle(color: color),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned.fill(
                  child: AnimatedContainer(
                    duration: TapMotion.fast,
                    decoration: BoxDecoration(
                      color: background,
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * px),
                      boxShadow: dragging
                          ? [
                              BoxShadow(color: c.border, spreadRadius: px),
                              BoxShadow(
                                color: const Color(0x2e000000),
                                offset: Offset(0, 4 * px),
                                blurRadius: 12 * px,
                                spreadRadius: -4 * px,
                              ),
                            ]
                          : null,
                    ),
                  ),
                ),
                // 相鄰兩個沒選中的標籤之間一條細線（像 Chrome）。
                Positioned(
                  left: -2 * px,
                  top: 8 * px,
                  bottom: 8 * px,
                  width: px,
                  child: IgnorePointer(
                    child: AnimatedOpacity(
                      duration: TapMotion.fast,
                      opacity: rule ? 1 : 0,
                      child: ColoredBox(color: c.border),
                    ),
                  ),
                ),
                Row(
                  children: [
                    Expanded(child: child),
                    close,
                    SizedBox(width: 6 * px),
                  ],
                ),
                // 有新回复：關閉鈕的位置先放一個圓點，滑過才換成關閉鈕。
                if (unread && !hover)
                  Positioned(
                    right: 11 * px,
                    top: (34 - 7) / 2 * px,
                    child: IgnorePointer(
                      child: Container(
                        width: 7 * px,
                        height: 7 * px,
                        decoration: BoxDecoration(color: c.brandFill, shape: BoxShape.circle),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 用外框時（ui/notch_frame.dart）：目前的標籤自己沒有底，是頁面往上突出的那一塊；其他的只有字，滑過時一層淡底，
  /// 右邊浮出關閉鈕。
  Widget _framed(TapColors c, double px, NotchTone tone) => Positioned(
    left: left,
    top: 6 * px,
    width: width,
    height: 40 * px,
    child: _Shift(
      dx: shift,
      animate: animate,
      child: NotchAnchor(
        slot: NotchSlot.tab,
        active: active,
        child: MouseRegion(
          onEnter: (event) => onHover(true, mouse: event.kind == PointerDeviceKind.mouse),
          onExit: (event) => onHover(false, mouse: event.kind == PointerDeviceKind.mouse),
          child: DefaultTextStyle.merge(
            style: TextStyle(color: active || hover || dragging ? c.fg : c.mutedFg),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned.fill(
                  // 拖動中的蓋在別的標籤上：底不透明，底下的字不會疊在一起。
                  top: active ? 0 : 4 * px,
                  bottom: active ? 2 * px : 6 * px,
                  left: active ? 0 : px,
                  right: active ? 0 : px,
                  child: AnimatedContainer(
                    duration: TapMotion.fast,
                    decoration: BoxDecoration(
                      color: active
                          ? (dragging ? tone.page : tone.page.withValues(alpha: 0))
                          : dragging
                          ? Color.alphaBlend(c.fg.withValues(alpha: 0.06), tone.chrome)
                          : c.fg.withValues(alpha: hover ? 0.05 : 0),
                      borderRadius: active
                          ? BorderRadius.vertical(top: Radius.circular(9 * px))
                          : BorderRadius.circular(7 * px),
                    ),
                  ),
                ),
                // 內容的中線比突出的正中間高 2：跟右邊那一排按鈕、macOS 的紅黃綠看起來在同一條線上。
                Positioned.fill(right: (active || hover ? 26 : 8) * px, bottom: 4 * px, child: child),
                Positioned(
                  right: 6 * px,
                  top: 0,
                  bottom: 4 * px,
                  child: Center(child: close),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// 標籤上標題的字：用外框時 13（目前的 600），主題自己畫標籤列時 12.5（目前的 500）。
TextStyle _tabTitle({required bool active, required bool framed, Color? color}) => framed
    ? TapText.sans(12.0714, height: 16, weight: active ? FontWeight.w600 : FontWeight.w400, color: color)
    : TapText.sans(11.6071, height: 14.5089, weight: active ? FontWeight.w500 : FontWeight.w400, color: color);

/// 拖動中讓位的平移（`transform: translateX`，160ms）：放開的那一刻（[animate] 是 false）直接到位。
class _Shift extends StatefulWidget {
  const _Shift({required this.dx, required this.animate, required this.child});

  final double dx;
  final bool animate;
  final Widget child;

  @override
  State<_Shift> createState() => _ShiftState();
}

class _ShiftState extends State<_Shift> with SingleTickerProviderStateMixin {
  late final _motion = AnimationController(vsync: this, duration: TapMotion.fast);
  late double _from = widget.dx;
  late double _to = widget.dx;

  double get _value => _from + (_to - _from) * tapEase.transform(_motion.value);

  @override
  void didUpdateWidget(_Shift old) {
    super.didUpdateWidget(old);
    if (widget.dx == _to) return;
    if (!widget.animate) {
      _motion.stop();
      _from = _to = widget.dx;
      return;
    }
    _from = _motion.isAnimating ? _value : _to;
    _to = widget.dx;
    _motion.forward(from: 0);
  }

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _motion,
    builder: (context, child) =>
        Transform.translate(offset: Offset(_motion.isAnimating ? _value : _to, 0), child: child),
    child: widget.child,
  );
}

/// 標籤可以點的那一塊（`.tab-main`）：左邊 10、圖示 16、隔 7、標題與底下那一句，右邊 4。點了換過去（拖過的不算）、
/// 右鍵打開選單、中鍵關掉、方向鍵換焦點。
class _TabMain extends StatefulWidget {
  const _TabMain({
    required this.focus,
    required this.traverse,
    required this.label,
    required this.hint,
    required this.selected,
    required this.onKey,
    required this.onTap,
    required this.pending,
    required this.icon,
    required this.title,
    required this.active,
    required this.status,
    this.titleWidth,
    this.slot,
    this.onDown,
    this.onPrefetchDown,
    this.onMove,
    this.onUp,
    this.onCancel,
    this.onMenu,
    this.onMiddle,
  });

  final FocusNode focus;

  /// 只有作用中的標籤在 Tab 鍵的順序裡（其他的用方向鍵換過去）。
  final bool traverse;
  final String label;
  final String hint;
  final bool selected;
  final KeyEventResult Function(KeyEvent event) onKey;
  final VoidCallback onTap;

  /// 按下時記著的指標（拖過的是 null：放開時不算點選）。
  final int? Function() pending;
  final Widget icon;
  final String title;
  final bool active;
  final RowStatus? status;

  /// 標題排起來多寬（用外框時）：放得下就不淡出。
  final double? titleWidth;

  /// 圖示那一格連同後面的間隔多寬；沒給時照圖示的大小。
  final double? slot;
  final ValueChanged<PointerDownEvent>? onDown;
  final VoidCallback? onPrefetchDown;
  final ValueChanged<PointerMoveEvent>? onMove;
  final ValueChanged<PointerUpEvent>? onUp;
  final ValueChanged<PointerCancelEvent>? onCancel;
  final ValueChanged<Offset>? onMenu;
  final VoidCallback? onMiddle;

  @override
  State<_TabMain> createState() => _TabMainState();
}

class _TabMainState extends State<_TabMain> {
  static const _nonMouseTapDevices = <PointerDeviceKind>{
    PointerDeviceKind.touch,
    PointerDeviceKind.stylus,
    PointerDeviceKind.invertedStylus,
    PointerDeviceKind.unknown,
  };

  /// 按下的指標與那時按著哪幾顆鍵（放開時看是點選、中鍵還是右鍵）；中途重畫（滑過的底色）也記著。
  int? _down;
  var _buttons = 0;

  void _activateNonMouseTap() {
    widget.onPrefetchDown?.call();
    widget.onTap();
  }

  // 用鍵盤移到這個標籤時畫焦點的外框（`.tab-main:focus-visible`：畫在裡面、離邊 2，圓角 9；ui/key_focus.dart）。
  @override
  void initState() {
    super.initState();
    widget.focus.addListener(_ring);
    KeyModality.instance.keyboard.addListener(_ring);
  }

  @override
  void didUpdateWidget(_TabMain old) {
    super.didUpdateWidget(old);
    if (old.focus != widget.focus) {
      old.focus.removeListener(_ring);
      widget.focus.addListener(_ring);
    }
  }

  @override
  void dispose() {
    widget.focus.removeListener(_ring);
    KeyModality.instance.keyboard.removeListener(_ring);
    super.dispose();
  }

  void _ring() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    // 滑鼠停著時浮出的說明跟無障礙說明同一句（網頁端 `.tab-main` 的 title）。
    return TitleTip(message: widget.hint, child: _tab(UiScale.touchOf(context) ? 1.0 : desktopPx));
  }

  Widget _tab(double px) {
    final widget = this.widget;
    return Focus(
      focusNode: widget.focus,
      skipTraversal: !widget.traverse,
      onKeyEvent: (_, event) {
        if (event is! KeyUpEvent &&
            (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.space)) {
          _activateNonMouseTap();
          return KeyEventResult.handled;
        }
        return widget.onKey(event);
      },
      child: Semantics(
        container: true,
        button: true,
        selected: widget.selected,
        label: widget.label,
        hint: widget.hint,
        onTap: _activateNonMouseTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: BrowserContextMenuGuard(
            enabled: widget.onMenu != null,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (event) {
                if (event.kind != PointerDeviceKind.mouse) return;
                _down = event.pointer;
                _buttons = event.buttons;
                // 右鍵：在指標旁邊打開選單。
                if (event.buttons & kSecondaryButton != 0) {
                  widget.onMenu?.call(event.position);
                  return;
                }
                if (event.buttons & kMiddleMouseButton == 0) {
                  widget.onPrefetchDown?.call();
                }
                if (event.buttons & kPrimaryButton != 0) widget.onDown?.call(event);
              },
              onPointerMove: (event) {
                if (event.kind != PointerDeviceKind.mouse) return;
                widget.onMove?.call(event);
              },
              onPointerUp: (event) {
                if (event.kind != PointerDeviceKind.mouse) return;
                final pointer = _down;
                _down = null;
                widget.onUp?.call(event);
                if (pointer != event.pointer) return;
                // 中鍵：關閉，不要捲動。
                if (_buttons & kMiddleMouseButton != 0) {
                  widget.onMiddle?.call();
                  return;
                }
                if (_buttons & kPrimaryButton == 0) return;
                // 拖過的不算點選（網頁端放開後瀏覽器補的 click 不理）。
                if (widget.onDown != null && widget.pending() != event.pointer) return;
                widget.onTap();
              },
              onPointerCancel: (event) {
                if (event.kind != PointerDeviceKind.mouse) return;
                _down = null;
                widget.onCancel?.call(event);
              },
              child: RawGestureDetector(
                behavior: HitTestBehavior.opaque,
                gestures: {
                  TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                    () => TapGestureRecognizer(debugOwner: this, supportedDevices: _nonMouseTapDevices),
                    (recognizer) => recognizer.onTap = _activateNonMouseTap,
                  ),
                },
                child: CustomPaint(
                  foregroundPainter: widget.focus.hasPrimaryFocus && KeyModality.instance.keyboard.value
                      ? FocusRingPainter(
                          TapTheme.colorsOf(context).focusRing,
                          radius: TapSizes.radiusSm * 9 / 8 * px,
                          unit: px,
                          offset: -2,
                        )
                      : null,
                  child: Padding(
                    padding: NotchScope.of(context) == null
                        ? EdgeInsets.only(left: 10 * px, right: 4 * px)
                        : EdgeInsets.only(left: 11 * px),
                    child: Row(
                      children: [
                        if (widget.titleWidth == null) ...[
                          SizedBox(
                            width: 16 * px,
                            height: 16 * px,
                            child: Center(child: widget.icon),
                          ),
                          SizedBox(width: 7 * px),
                        ] else
                          AnimatedContainer(
                            duration: TapMotion.fast,
                            curve: tapEase,
                            width: (widget.slot ?? 18) * px,
                            height: 16 * px,
                            alignment: Alignment.centerLeft,
                            child: widget.slot == null
                                ? SizedBox(
                                    width: 12 * px,
                                    child: Center(child: widget.icon),
                                  )
                                : null,
                          ),
                        Expanded(
                          child: _TabText(
                            title: widget.title,
                            active: widget.active,
                            status: widget.status,
                            width: widget.titleWidth,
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
      ),
    );
  }
}

/// 標題（12.5、行高 1.25，作用中的粗一點）與底下那一句（10.5，會話欄第二行同一套顏色）；沒有那一句時只有標題一行。
/// 放不下時右邊 14 淡出，不加省略號。
class _TabText extends StatelessWidget {
  const _TabText({required this.title, required this.active, required this.status, this.width});

  final String title;
  final bool active;
  final RowStatus? status;
  final double? width;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final color = DefaultTextStyle.of(context).style.color ?? c.mutedFg;
    final status = this.status;
    if (NotchScope.of(context) != null) {
      final text = Text(
        title,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.clip,
        style: _tabTitle(active: active, framed: true, color: color),
      );
      final full = SizedBox(width: double.infinity, child: text);
      return LayoutBuilder(
        builder: (context, box) => (width ?? 0) > box.maxWidth + 0.5 ? _Faded(px: px, child: full) : full,
      );
    }
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Faded(
          px: px,
          child: Text(
            title,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.clip,
            style: _tabTitle(active: active, framed: false, color: color),
          ),
        ),
        if (status != null)
          _Faded(
            px: px,
            child: Text(
              status.text,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.clip,
              style: TapText.sans(
                9.75,
                height: 12.1875,
                weight: active && status.tone == RowTone.done ? FontWeight.w500 : FontWeight.w400,
                color: switch (status.tone) {
                  RowTone.attention => mix(c.warning, 0.75, c.fg),
                  RowTone.busy || RowTone.done => active ? c.brand : c.mutedFg,
                  RowTone.idle => c.mutedFg,
                },
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
      ],
    );
  }
}

/// 右邊 14 淡出（`mask-image: linear-gradient(to right, #000 calc(100% - 14px), transparent)`）。
class _Faded extends StatelessWidget {
  const _Faded({required this.px, required this.child});

  final double px;
  final Widget child;

  @override
  Widget build(BuildContext context) => ShaderMask(
    blendMode: BlendMode.dstIn,
    shaderCallback: (rect) {
      final edge = rect.width <= 0 ? 0.0 : (1 - 14 * px / rect.width).clamp(0.0, 1.0);
      return LinearGradient(
        colors: const [Color(0xff000000), Color(0xff000000), Color(0x00000000)],
        stops: [0, edge, 1],
      ).createShader(rect);
    },
    child: child,
  );
}

/// 標籤上的 CLI 圖示（16 見方，圖示 14），右下角疊著狀態點，外面一圈標籤列的底色。
class _AgentGlyph extends StatelessWidget {
  const _AgentGlyph({required this.session, required this.state, this.busy = false});

  final Session session;
  final GlyphState state;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return SizedBox(
      width: 16 * px,
      height: 16 * px,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          AgentIcon(session.agent, size: 14 * px),
          Positioned(
            right: -3 * px,
            bottom: -2 * px,
            child: Container(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                boxShadow: [BoxShadow(color: c.surface, spreadRadius: 2 * px)],
              ),
              child: StateGlyph(state, busy: busy),
            ),
          ),
        ],
      ),
    );
  }
}

/// 一組方案的一個字母（`.tab-plan`）：20 見方、圓角 5、600 的字；看著的那一個淡品牌色底、品牌色字，還沒打開的淡一點，
/// 「统」看著時是實心的品牌色。右下角是那個方案的狀態點（縮成 0.7）。
class _PlanLetter extends StatefulWidget {
  const _PlanLetter({
    required this.session,
    required this.lead,
    required this.here,
    required this.opened,
    required this.now,
    required this.onTap,
    this.onPrefetchDown,
    this.onHoverEnter,
    this.onHoverExit,
  });

  final Session session;
  final bool lead;
  final bool here;
  final bool opened;
  final int now;
  final VoidCallback onTap;
  final VoidCallback? onPrefetchDown;
  final VoidCallback? onHoverEnter;
  final VoidCallback? onHoverExit;

  @override
  State<_PlanLetter> createState() => _PlanLetterState();
}

class _PlanLetterState extends State<_PlanLetter> {
  var _hover = false;
  PointerDeviceKind? _downKind;

  void _handleTap() {
    final kind = _downKind;
    _downKind = null;
    if (kind != PointerDeviceKind.mouse) {
      widget.onPrefetchDown?.call();
    }
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final plan = widget.session;
    final letter = widget.lead ? '统' : (plan.compare?.plan ?? '');
    final name = widget.lead ? '统筹' : '方案 $letter';
    final state = sessionState(plan, widget.now);
    final (Color? background, Color color) = switch (widget) {
      _PlanLetter(lead: true, here: true) => (c.brandFill, c.brandFg),
      _PlanLetter(here: true) => (c.brandSoft, c.brand),
      _ when _hover => (c.fg.withValues(alpha: 0.08), c.fg),
      _PlanLetter(opened: false) => (null, c.mutedFg),
      _ => (null, c.fg2),
    };
    final waiting = widget.lead && plan.compare?.brief != null;
    final hint =
        '$name · ${agentNameOf(plan.agent)} · ${waiting ? '等各方案做完' : stateLabels[state]}${widget.opened ? '' : '（尚未打开）'}';
    return TitleTip(
      message: hint,
      child: Semantics(
        container: true,
        button: true,
        selected: widget.here,
        label: name,
        hint: hint,
        onTap: _handleTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (event) {
            setState(() => _hover = true);
            if (event.kind == PointerDeviceKind.mouse) widget.onHoverEnter?.call();
          },
          onExit: (event) {
            setState(() => _hover = false);
            if (event.kind == PointerDeviceKind.mouse) widget.onHoverExit?.call();
          },
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: widget.onPrefetchDown == null
                ? null
                : (event) {
                    _downKind = event.kind;
                    if (event.kind != PointerDeviceKind.mouse) return;
                    if ((event.buttons & kPrimaryButton) == 0) return;
                    widget.onPrefetchDown!();
                  },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _handleTap,
              child: Container(
                constraints: BoxConstraints(minWidth: 20 * px),
                height: 20 * px,
                padding: widget.lead ? EdgeInsets.symmetric(horizontal: 3 * px) : null,
                decoration: BoxDecoration(
                  color: background,
                  borderRadius: BorderRadius.circular(TapSizes.radiusXs * px),
                ),
                child: Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.center,
                  children: [
                    Text(
                      letter,
                      style: TapText.sans(10.6786, height: 16.0179, weight: FontWeight.w600, color: color),
                    ),
                    Positioned(
                      right: (widget.lead ? -4 : -1) * px,
                      bottom: -1 * px,
                      child: Transform.scale(
                        scale: 0.7,
                        child: StateGlyph(
                          GlyphState.values.byName(state.name),
                          busy: isSessionBusy(widget.session, widget.now),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 關閉鈕（`.tab-close`）：18 見方的圓、X 13；作用中的與滑過的標籤才看得到（看不到時照樣按得到，跟網頁端一樣）。
class _CloseButton extends StatefulWidget {
  const _CloseButton({required this.label, required this.tip, required this.shown, required this.onTap});

  final String label;

  /// 滑鼠停著時浮出的說明（網頁端 `.tab-close` 的 title：「结束会话（会先确认）」「关闭标签」）。
  final String tip;
  final bool shown;
  final VoidCallback onTap;

  @override
  State<_CloseButton> createState() => _CloseButtonState();
}

class _CloseButtonState extends State<_CloseButton> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return TitleTip(
      message: widget.tip,
      child: Semantics(
        container: true,
        button: true,
        label: widget.label,
        hint: widget.tip,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Opacity(
              opacity: widget.shown ? 1 : 0,
              child: Container(
                width: 18 * px,
                height: 18 * px,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: _hover ? c.fg.withValues(alpha: 0.1) : null, shape: BoxShape.circle),
                child: TapIconView(TapIcon.x, size: 13 * px, stroke: 2, color: _hover ? c.fg : c.mutedFg),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 最右邊的「+」（`.tabbar-new`）：30 見方、圓角 9，滑過淡淡的 --fg（6%）。
class _NewButton extends StatefulWidget {
  const _NewButton({required this.onTap});

  final VoidCallback onTap;

  @override
  State<_NewButton> createState() => _NewButtonState();
}

class _NewButtonState extends State<_NewButton> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return TitleTip(
      message: '新建会话',
      child: FocusTap(
        onTap: widget.onTap,
        radius: TapSizes.radiusSm * 9 / 8 * px,
        unit: px,
        child: Semantics(
          container: true,
          button: true,
          label: '新建会话',
          onTap: widget.onTap,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: Container(
                width: 30 * px,
                height: 30 * px,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: _hover ? c.fg.withValues(alpha: 0.06) : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * px),
                ),
                child: TapIconView(TapIcon.plus, size: 16 * px, color: _hover ? c.fg : c.mutedFg),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 標籤放不下、左右捲時：哪一邊還有標籤，那一邊淡出 28。[content]、[view] 是標籤排起來的寬與看得到的寬（捲動的範圍
/// 照它們算，換標籤、改寬度的那一格就對）。
class _Fade extends StatelessWidget {
  const _Fade({required this.scroll, required this.content, required this.view, required this.px, required this.child});

  final ScrollController scroll;
  final double content;
  final double view;
  final double px;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: scroll,
    builder: (context, child) {
      final offset = scroll.hasClients ? scroll.offset : 0.0;
      final start = offset > 1;
      final end = offset + view < content - 1;
      if (!start && !end) return child!;
      return ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (rect) {
          final edge = rect.width <= 0 ? 0.0 : (28 * px / rect.width).clamp(0.0, 0.5);
          return LinearGradient(
            colors: [
              start ? const Color(0x00000000) : const Color(0xff000000),
              const Color(0xff000000),
              const Color(0xff000000),
              end ? const Color(0x00000000) : const Color(0xff000000),
            ],
            stops: [0, edge, 1 - edge, 1],
          ).createShader(rect);
        },
        child: child,
      );
    },
    child: child,
  );
}
