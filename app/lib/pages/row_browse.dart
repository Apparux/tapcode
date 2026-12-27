// 電腦上按住會話欄左邊那一欄記號上下滑：指標停在哪一列，正文頁就先換成那個會話的最後一問一答，放開才真的打開；移出會話欄
// 80 或按 Esc 就回到原來的會話。翻看期間不開標籤、不標已讀、不搶輸入權，看完不想開就跟沒看過一樣。
// - 手勢在 [RowBrowseArea]（包著會話欄的清單），看著哪一個在 [RowBrowse]，正文頁上蓋的那一頁在 [RowBrowseStage]。
// - 只給滑鼠用：觸控上下拖是捲清單。
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/models.dart';
import '../logic/agent_kinds.dart' show agentNameOf;
import '../logic/seen.dart' show isUnread;
import '../logic/session_order.dart' show lastActive;
import '../logic/title.dart';
import '../logic/format.dart';
import '../logic/view_prefs.dart' show chatColumn, columnInset;
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/controls.dart' show mix;
import '../ui/notch_frame.dart';
import '../ui/outset.dart';
import '../ui/state_mark.dart';
import '../ui/ui_scale.dart';
import '../ui/view_prefs.dart' show ChatText, ViewPrefs;

/// 翻看到哪一個會話；沒在翻看時是 null。
typedef RowBrowse = ValueNotifier<String?>;

/// 最後一問一答從哪裡拿：[of] 是現在知道的，[request] 是去讀，讀到時 [changes] 通知。
typedef BrowseDigests = ({
  Listenable changes,
  ({String? ask, String? reply})? Function(Session session) of,
  void Function(Session session) request,
});

class RowBrowseArea extends StatefulWidget {
  const RowBrowseArea({
    super.key,
    required this.browse,
    required this.rows,
    required this.lead,
    required this.scroll,
    required this.onOpen,
    required this.child,
  });

  /// null 時沒有這個手勢（手機、選擇多個會話時）。
  final RowBrowse? browse;

  /// 清單裡每一列的位置（會話 id → 那一列）。
  final Map<String, BuildContext> rows;

  /// 從列的左緣算起，按在多寬以內才算按著記號。
  final double lead;
  final ScrollController scroll;
  final ValueChanged<String> onOpen;
  final Widget child;

  @override
  State<RowBrowseArea> createState() => _RowBrowseAreaState();
}

class _RowBrowseAreaState extends State<RowBrowseArea> {
  /// 上下移動超過這麼多才開始翻看：只是點一下不算。
  static const _slop = 8.0;

  /// 移出會話欄這麼遠就取消，移回來接著翻看。
  static const _leave = 80.0;

  /// 靠近上下緣這麼近時清單跟著捲。
  static const _edge = 28.0;

  int? _pointer;
  var _from = Offset.zero;
  var _at = Offset.zero;
  var _on = false;
  Timer? _creep;

  RenderBox? get _box => context.findRenderObject() as RenderBox?;

  @override
  void didUpdateWidget(RowBrowseArea old) {
    super.didUpdateWidget(old);
    // 翻看到一半換成選擇、手機排法：當作沒發生過。
    if (old.browse != widget.browse) {
      final stale = old.browse;
      if (_on) WidgetsBinding.instance.addPostFrameCallback((_) => stale?.value = null);
      _end();
    }
  }

  @override
  void dispose() {
    _end();
    super.dispose();
  }

  void _end() {
    _pointer = null;
    _creep?.cancel();
    _creep = null;
    if (_on) HardwareKeyboard.instance.removeHandler(_key);
    _on = false;
  }

  bool _key(KeyEvent event) {
    if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.escape) return false;
    widget.browse?.value = null;
    _end();
    return true;
  }

  /// 指標高度上的那一列；[lead] 時還要按在記號那一欄。
  String? _rowAt(Offset global, {bool lead = false}) {
    for (final MapEntry(:key, :value) in widget.rows.entries) {
      if (!value.mounted) continue;
      final box = value.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) continue;
      final local = box.globalToLocal(global);
      if (local.dy < 0 || local.dy >= box.size.height) continue;
      // 成員列往內縮：記號左邊的空白也算按在記號上。
      if (lead && local.dx > widget.lead) continue;
      return key;
    }
    return null;
  }

  void _down(PointerDownEvent event) {
    if (widget.browse == null || _pointer != null) return;
    if (event.kind != PointerDeviceKind.mouse || event.buttons != kPrimaryButton) return;
    if (_rowAt(event.position, lead: true) == null) return;
    _pointer = event.pointer;
    _from = event.position;
  }

  void _move(PointerMoveEvent event) {
    if (event.pointer != _pointer) return;
    _at = event.position;
    if (!_on) {
      final gone = _at - _from;
      if (gone.dy.abs() <= _slop || gone.dy.abs() < gone.dx.abs()) return;
      _on = true;
      HardwareKeyboard.instance.addHandler(_key);
      _creep = Timer.periodic(const Duration(milliseconds: 16), (_) => _scroll());
    }
    _update();
  }

  void _update() {
    final box = _box;
    if (box == null || !box.hasSize) return;
    final local = box.globalToLocal(_at);
    if (local.dx < -_leave || local.dx > box.size.width + _leave) {
      widget.browse?.value = null;
      return;
    }
    // 移到清單上緣、下緣外時算最邊上那一列。
    final inside = box.localToGlobal(Offset(box.size.width / 2, local.dy.clamp(1, box.size.height - 1)));
    final id = _rowAt(inside);
    // 標題、空白處維持上一個，不閃回原來的會話。
    if (id != null) {
      widget.browse?.value = id;
    } else if (widget.browse?.value == null) {
      widget.browse?.value = _rowAt(_from);
    }
  }

  void _scroll() {
    final box = _box;
    if (box == null || !box.hasSize || !widget.scroll.hasClients) return;
    final y = box.globalToLocal(_at).dy;
    final over = y < _edge
        ? y - _edge
        : y > box.size.height - _edge
        ? y - (box.size.height - _edge)
        : 0.0;
    if (over == 0) return;
    final position = widget.scroll.position;
    final next = (position.pixels + over.clamp(-_edge, _edge) / 3).clamp(0.0, position.maxScrollExtent);
    if (next == position.pixels) return;
    widget.scroll.jumpTo(next);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _on) _update();
    });
  }

  void _up(PointerEvent event) {
    if (event.pointer != _pointer) return;
    final picked = _on && event is PointerUpEvent ? widget.browse?.value : null;
    final browsing = _on;
    _end();
    if (picked != null) widget.onOpen(picked);
    if (browsing) widget.browse?.value = null;
  }

  @override
  Widget build(BuildContext context) =>
      Listener(onPointerDown: _down, onPointerMove: _move, onPointerUp: _up, onPointerCancel: _up, child: widget.child);
}

/// 正文頁：翻看時上面蓋著那個會話的一頁（標籤列照舊）。翻看到的就是正在看的那一個時不蓋，直接看到它自己。
class RowBrowseStage extends StatelessWidget {
  const RowBrowseStage({
    super.key,
    required this.browse,
    required this.workspace,
    required this.activeId,
    required this.top,
    this.digests,
    required this.child,
  });

  final RowBrowse browse;
  final Workspace workspace;
  final String? activeId;

  /// 標籤列的高（沒有標籤列時是 0）。
  final double top;
  final BrowseDigests? digests;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      child,
      ValueListenableBuilder(
        valueListenable: browse,
        builder: (context, id, _) {
          final session = id == null || id == activeId ? null : workspace.session(id);
          if (session == null) return const SizedBox.shrink();
          return Positioned(
            left: 0,
            right: 0,
            top: top,
            bottom: 0,
            child: IgnorePointer(
              child: _BrowsePage(key: ValueKey(session.id), session: session, workspace: workspace, digests: digests),
            ),
          );
        },
      ),
    ],
  );
}

class _BrowsePage extends StatefulWidget {
  const _BrowsePage({super.key, required this.session, required this.workspace, required this.digests});

  final Session session;
  final Workspace workspace;
  final BrowseDigests? digests;

  @override
  State<_BrowsePage> createState() => _BrowsePageState();
}

class _BrowsePageState extends State<_BrowsePage> {
  Timer? _settle;

  @override
  void initState() {
    super.initState();
    // 快速滑過的不讀，停著一會兒的才讀。
    _settle = Timer(const Duration(milliseconds: 120), () => widget.digests?.request(widget.session));
  }

  @override
  void dispose() {
    _settle?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final tone = NotchScope.of(context);
    final digests = widget.digests;
    return ColoredBox(
      color: tone?.page ?? c.bg,
      // 字級、欄寬與內距都跟對話頁同一個來源：放開之後換成真的對話，字停在原處、不橫移。
      child: ChatText.fromPrefs(
        context,
        child: LayoutBuilder(
          builder: (context, box) {
            final column = chatColumn(box.maxWidth, ViewPrefs.of(context).chatWidth, px: desktopPx);
            final out = chatOutset(context);
            final side = columnInset(box.maxWidth, column, least: 32 * desktopPx) + out;
            return digests == null
                ? _page(context, c, side, out, null)
                : ListenableBuilder(
                    listenable: digests.changes,
                    builder: (context, _) => _page(context, c, side, out, digests.of(widget.session)),
                  );
          },
        ),
      ),
    );
  }

  Widget _page(BuildContext context, TapColors c, double side, double out, ({String? ask, String? reply})? digest) {
    const px = desktopPx;
    final session = widget.session;
    final now = DateTime.now().millisecondsSinceEpoch;
    final unread = isUnread(session);
    final status = rowStatus(session, now, unread);
    final project = widget.workspace.projects.where((item) => item.id == session.projectId).firstOrNull?.name;
    final ask = digest?.ask?.trim() ?? '';
    final reply = digest?.reply?.trim() ?? '';
    final small = TapText.sans(11.6071, height: 18, color: c.mutedFg);
    return Column(
      children: [
        Expanded(
          child: ClipRect(
            child: OverflowBox(
              alignment: Alignment.topCenter,
              minHeight: 0,
              maxHeight: double.infinity,
              child: Padding(
                padding: EdgeInsets.fromLTRB(side, 26 * px, side, 24 * px),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 記號掛在左邊的留白裡：有沒有記號，標題都跟正文同一條左緣。
                    Outset(
                      left: 20 * px,
                      child: Row(
                        spacing: 9 * px,
                        children: [
                          StateMark(markOf(session, now, unread: unread), size: 11 * px),
                          Expanded(
                            child: Text(
                              displayTitle(session),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(13.9286, height: 21, weight: FontWeight.w600, color: c.fg),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 3 * px),
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: [
                              if (project != null && project.isNotEmpty) project,
                              agentNameOf(session.agent),
                              relativeTime(lastActive(session), now),
                            ].join(' · '),
                          ),
                          if (status != null)
                            TextSpan(
                              text: ' · ${status.text}',
                              style: status.tone == RowTone.attention
                                  ? TextStyle(color: mix(c.warning, 0.75, c.fg))
                                  : null,
                            ),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: small,
                    ),
                    if (ask.isNotEmpty) ...[
                      const SizedBox(height: 28 * px),
                      Outset.sides(
                        out,
                        child: FractionallySizedBox(
                          alignment: Alignment.centerRight,
                          widthFactor: 0.78,
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: c.bubble,
                                borderRadius: BorderRadius.circular(TapSizes.radiusLg),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 16 * px, vertical: 10 * px),
                                child: Text(
                                  ask,
                                  maxLines: 6,
                                  overflow: TextOverflow.ellipsis,
                                  style: ChatText.style(
                                    context,
                                    height: 1.6,
                                    weight: FontWeight.w500,
                                    color: c.bubbleFg,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                    if (reply.isNotEmpty) ...[
                      const SizedBox(height: 22 * px),
                      Text(reply, style: ChatText.style(context, height: 1.6, color: c.fg)),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 22 * px, top: 10 * px),
          child: Text('松开打开 · 移回页面取消', style: small),
        ),
      ],
    );
  }
}
