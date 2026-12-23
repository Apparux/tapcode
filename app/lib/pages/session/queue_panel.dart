// 輸入卡頂端的待發送清單：⚡ 送進 CLI、還沒插入的訊息（「待插入」，看終端時才列；對話視圖裡畫成對話最後面淡的氣泡），
// 以及排隊等這一輪結束的訊息。佇列在後端，手機鎖屏時也會送出，各裝置看到同一份。
// 每一則寫明走到哪裡：待發送、發送中、發送失敗（寫明原因；可能已經寫進一部分的，重送前先確認）。
// 自動送出的團隊通知與派工與使用者訊息分開顯示，不計入「排队」以免混淆：
// 同一塊的最上面一條淡色的「团队通知待送达 N 条」，鈴鐺圖示與「由 Tap-Code 自动发送」跟對話裡的團隊通知卡片
// 一樣；點了展開看每一則的內容，不能編輯、不能插入，發送失敗的照舊寫原因、可以重發或移除。放在同一塊的最上面：只多一列、
// 不多一道分隔線，使用者自己的清單仍貼著輸入框（編輯時看得到改的是哪一則）。
// 對應 web/src/QueuePanel.tsx 與 styles.css 的 .queue、.queue-row（含 .is-steer）、.queue-mark、.queue-actions、.queue-error。
// 內距、列高、圓點、按鈕、圖示都是寫死的 CSS 像素（電腦上乘 desktopPx），字級跟著介面大小。滑鼠移到按鈕上是淡灰底（`:hover`）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/models.dart';
import '../../logic/queue_source.dart';
import '../../logic/steer.dart' show PendingSteer;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/markdown.dart';
import '../../ui/toast.dart' show showToast;
import '../../ui/ui_scale.dart';

class QueuePanel extends StatefulWidget {
  const QueuePanel({
    super.key,
    required this.queue,
    this.steers = const [],
    this.formatText,
    required this.working,
    required this.waiting,
    required this.editing,
    required this.busy,
    required this.onSteer,
    required this.onEdit,
    required this.onRemove,
    required this.onRetry,
    this.onUndoRemove,
  });

  /// 會話的整條佇列（使用者的與自動送的都在，照後端送的順序）。
  final List<QueuedMessage> queue;

  /// ⚡ 送進 CLI、還沒插入的訊息（「待插入」，排在最上面）；對話視圖裡不列（畫在對話最後面）。
  final List<PendingSteer> steers;

  /// 顯示單列使用者排隊文字前的整理函式（例如統籌會話剝除團隊前言）；未提供時照原文字顯示。
  final String Function(String text)? formatText;

  /// CLI 正在工作時才有「插入当前回合」。
  final bool working;

  /// CLI 在等你回應（權限確認）：插入會把回車打進確認框，先停用。
  final bool waiting;

  /// 正在輸入卡裡編輯的那一則；正在處理（插入、刪除、重送）的那一則。
  final String? editing;
  final String? busy;
  final ValueChanged<QueuedMessage> onSteer;
  final ValueChanged<QueuedMessage> onEdit;
  final ValueChanged<QueuedMessage> onRemove;

  /// 傳送失敗的重新排隊。
  final ValueChanged<QueuedMessage> onRetry;

  /// 刪除排隊訊息後點擊 5 秒內可撤銷提示的恢復回呼（重新入隊）。
  final ValueChanged<QueuedMessage>? onUndoRemove;

  @override
  State<QueuePanel> createState() => _QueuePanelState();
}

class _QueuePanelState extends State<QueuePanel> {
  /// 可能已經寫進一部分、按了重送：先問一次。
  String? _confirming;

  /// 有發送失敗的、排著的又多：後面等著的只露第一則，其餘摺起來。
  var _expanded = false;

  /// 點擊單列文字就地展開查看多行全文的項目 ID。
  final _expandedRows = <String>{};

  void _removeWithUndo(QueuedMessage item) {
    widget.onRemove(item);
    final undo = widget.onUndoRemove;
    if (undo == null || !mounted) return;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null || overlay.context.getInheritedWidgetOfExactType<TapTheme>() == null) return;
    showToast(
      context,
      '已删除排队消息',
      duration: const Duration(seconds: 5),
      close: '关闭提示',
      action: (label: '撤销', run: () => undo(item)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final queue = userQueue(widget.queue);
    final team = teamQueue(widget.queue);
    final steers = widget.steers;
    if (queue.isEmpty && team.isEmpty && steers.isEmpty) return const SizedBox.shrink();
    final k = cssPx(context);
    // 發送失敗的自動訊息擋住使用者的訊息時（可能已寫進一部分；舊的後端是排在最前面的那一則），「排队」寫明在等它。
    final blocker = teamBlocker(widget.queue);
    final failed = queue.where((item) => item.state == 'failed').length;
    final firstWaiting = queue.indexWhere((item) => item.state != 'failed');
    final folding = failed > 0 && queue.length > 3 && !_expanded;
    final shown = folding
        ? [
            for (final (index, item) in queue.indexed)
              if (item.state == 'failed' || index == firstWaiting) item,
          ]
        : queue;
    final folded = folding ? queue.length - shown.length : 0;
    final head = queue.isEmpty
        ? ''
        : queue.first.state == 'failed'
        ? (queue.length > 1 ? '第 1 条发送失败，后面的消息暂不发送' : '发送失败，处理后再发')
        : blocker != null
        ? '${teamNoun(blocker)}发送失败，处理后再发'
        : widget.working
        ? '这一轮结束后依次发送'
        : widget.waiting
        ? '等待你回应后发送'
        : '即将发送';
    // 不給容器名稱：iOS 上有名稱的元素是一整塊，裡面的按鈕點不到、念不到（網頁端是 aria-label 的 section）。
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        padding: EdgeInsets.fromLTRB(8 * k, 6 * k, 8 * k, 4 * k),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(color: c.border, width: k),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (team.isNotEmpty)
              _TeamStrip(
                queue: widget.queue,
                items: team,
                busy: widget.busy,
                onRetry: widget.onRetry,
                onRemove: widget.onRemove,
              ),
            for (final steer in steers) _steer(c, steer, k),
            if (queue.isNotEmpty) ...[
              Padding(
                padding: EdgeInsets.fromLTRB(4 * k, 2 * k, 4 * k, 2 * k),
                child: Text(
                  '排队 ${queue.length} 条${failed > 0 && queue.first.state != 'failed' ? ' · $failed 条发送失败' : ''} · $head',
                  style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
                ),
              ),
              // 最多露四則（30 高）再捲。
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: (4 * 30 + 6) * k),
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [for (final item in shown) _row(c, item, queue.indexOf(item), k)],
                  ),
                ),
              ),
              if (folded > 0)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _expanded = true),
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(30 * k, 2 * k, 4 * k, 2 * k),
                    // `.queue-more`：滑鼠移到字上時字變深。按鈕只有字那麼寬（行內區塊），鍵盤的外框照字畫、方角。
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FocusTap(
                        onTap: () => setState(() => _expanded = true),
                        unit: k,
                        child: _Hover(
                          enabled: true,
                          builder: (hover) => Text(
                            '后面另有 $folded 条等待发送（展开）',
                            style: TapText.sans(11.1429, height: 16.7143, color: hover ? c.fg : c.mutedFg),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  /// 待插入的一則（`.queue-row.is-steer`，`role="status"`）：品牌色薄染的圓點裡一個 ⚡（13、線寬 2），後面「待插入」接訊息
  /// （一行，放不下的省略）；沒有按鈕。
  Widget _steer(TapColors c, PendingSteer steer, double k) => Semantics(
    liveRegion: true,
    child: Container(
      constraints: BoxConstraints(minHeight: 30 * k),
      padding: EdgeInsets.only(left: 4 * k),
      child: Row(
        children: [
          Container(
            width: 18 * k,
            height: 18 * k,
            decoration: BoxDecoration(color: c.brandSoft, shape: BoxShape.circle),
            alignment: Alignment.center,
            child: TapIconView(TapIcon.zap, size: 13 * k, stroke: 2, color: c.brand),
          ),
          SizedBox(width: 8 * k),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  // `.queue-text b`：品牌色、右邊 6（CSS 像素）。
                  TextSpan(
                    text: '待插入',
                    style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.brand),
                  ),
                  WidgetSpan(child: SizedBox(width: 6 * k)),
                  TextSpan(text: steer.text.replaceAll('\n', ' ')),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
            ),
          ),
        ],
      ),
    ),
  );

  /// 一則（`.queue-row`）；[k] 是 CSS 像素換成這裡的數。
  Widget _row(TapColors c, QueuedMessage item, int index, double k) {
    final state = item.state ?? 'pending';
    final sending = state == 'sending';
    final failed = state == 'failed';
    final busy = widget.busy == item.id;
    final confirming = _confirming == item.id;
    final text = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    final label = TapText.sans(
      11.6071,
      height: 17.4107,
      weight: FontWeight.w500,
      color: failed
          ? c.destructive
          : sending
          ? c.mutedFg
          : c.brand,
    );
    final error = [
      if (item.error != null && item.error!.isNotEmpty) item.error!,
      if (item.partial) _partialNote,
    ].join('；');
    final actions = <Widget>[
      if (confirming) ...[
        _TextAction(
          label: '重发',
          danger: true,
          onTap: busy
              ? null
              : () {
                  setState(() => _confirming = null);
                  widget.onRetry(item);
                },
        ),
        _TextAction(label: '取消', onTap: () => setState(() => _confirming = null)),
      ] else ...[
        if (failed)
          _IconAction(
            icon: TapIcon.rotateCcw,
            label: '重新发送',
            onTap: busy ? null : () => item.partial ? setState(() => _confirming = item.id) : widget.onRetry(item),
          ),
        if (widget.working && state == 'pending')
          _IconAction(
            icon: TapIcon.zap,
            label: '插入当前回合',
            onTap: widget.waiting || busy ? null : () => widget.onSteer(item),
          ),
        _IconAction(
          icon: TapIcon.pencil,
          size: 13,
          label: '编辑',
          onTap: sending || busy || widget.editing == item.id ? null : () => widget.onEdit(item),
        ),
        _IconAction(
          icon: TapIcon.x,
          size: 15,
          label: '删除',
          onTap: sending || busy ? null : () => _removeWithUndo(item),
        ),
      ],
    ];
    final touch = UiScale.touchOf(context);
    final rowExpanded = _expandedRows.contains(item.id);
    final rawText = widget.formatText?.call(item.text) ?? item.text;
    final alignTop = failed || rowExpanded;
    return Container(
      constraints: BoxConstraints(minHeight: touch ? 36 : 30 * k),
      padding: EdgeInsets.fromLTRB(4 * k, alignTop ? 4 * k : 0, 0, alignTop ? 4 * k : 0),
      decoration: BoxDecoration(
        color: widget.editing == item.id ? c.brandSoft : null,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Row(
        crossAxisAlignment: alignTop ? CrossAxisAlignment.start : CrossAxisAlignment.center,
        children: [
          Padding(
            padding: EdgeInsets.only(top: alignTop ? (touch ? 2 * k : k) : 0),
            child: Container(
              width: 18 * k,
              height: 18 * k,
              decoration: BoxDecoration(
                color: failed ? c.destructive.withValues(alpha: 0.12) : c.muted,
                shape: BoxShape.circle,
              ),
              alignment: Alignment.center,
              child: sending
                  ? Semantics(
                      label: '发送中',
                      child: Spinner(size: 12 * k, color: c.mutedFg),
                    )
                  : failed
                  ? Semantics(
                      label: '发送失败',
                      child: TapIconView(TapIcon.circleAlert, size: 14 * k, stroke: 2, color: c.destructive),
                    )
                  : Text(
                      '${index + 1}',
                      style: TapText.sans(
                        10.2143,
                        color: c.mutedFg,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
            ),
          ),
          SizedBox(width: 8 * k),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() {
                if (rowExpanded) {
                  _expandedRows.remove(item.id);
                } else {
                  _expandedRows.add(item.id);
                }
              }),
              child: Padding(
                padding: touch ? const EdgeInsets.symmetric(vertical: 4) : EdgeInsets.zero,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text.rich(
                      TextSpan(
                        children: [
                          // `.queue-text b` 的右邊 6 是 CSS 像素（不用空白：空白跟著字級變寬）。
                          if (sending || failed) ...[
                            TextSpan(text: sending ? '发送中' : '发送失败', style: label),
                            WidgetSpan(child: SizedBox(width: 6 * k)),
                          ],
                          TextSpan(text: rowExpanded ? rawText : rawText.replaceAll('\n', ' ')),
                        ],
                      ),
                      maxLines: rowExpanded ? null : 1,
                      overflow: rowExpanded ? TextOverflow.visible : TextOverflow.ellipsis,
                      style: text,
                    ),
                    if (failed && (confirming || error.isNotEmpty))
                      Padding(
                        padding: EdgeInsets.only(top: 2 * k),
                        child: Semantics(
                          liveRegion: true,
                          child: Text(
                            confirming ? _confirmRetry : error,
                            style: TapText.sans(10.6786, height: 15.484, color: c.destructive),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          SizedBox(width: 8 * k),
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: touch ? 6 : 0,
            children: [
              for (final (index, action) in actions.indexed)
                // 排第一的動作（不只一個時）是品牌色（`.queue-actions button:first-child:not(:only-child)`）。
                index == 0 && actions.length > 1 && action is _IconAction
                    ? _IconAction(
                        icon: action.icon,
                        size: action.size,
                        label: action.label,
                        onTap: action.onTap,
                        brand: true,
                      )
                    : action,
            ],
          ),
        ],
      ),
    );
  }
}

/// Tap-Code 自動送、還沒送達的團隊通知與派工：一條淡色的列（鈴鐺、「团队通知待送达 N 条」、「由 Tap-Code 自动发送」、
/// 右邊展開箭頭）。收著時只另列發送失敗的（寫原因，「重发」「移除」）；展開後每一則一塊，照 Markdown 畫內容，整塊有最大
/// 高度、可捲動。沒有編輯、沒有插入當前回合。
class _TeamStrip extends StatefulWidget {
  const _TeamStrip({
    required this.queue,
    required this.items,
    required this.busy,
    required this.onRetry,
    required this.onRemove,
  });

  /// 整條佇列（說明失敗的那一則擋住了哪些）。
  final List<QueuedMessage> queue;
  final List<QueuedMessage> items;
  final String? busy;
  final ValueChanged<QueuedMessage> onRetry;
  final ValueChanged<QueuedMessage> onRemove;

  @override
  State<_TeamStrip> createState() => _TeamStripState();
}

class _TeamStripState extends State<_TeamStrip> {
  var _open = false;

  /// 可能已經寫進一部分、按了重發：先問一次。
  String? _confirming;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final items = widget.items;
    final failed = [
      for (final item in items)
        if (item.state == 'failed') item,
    ];
    final title = teamPendingText(items);
    final muted = TapText.sans(10.6786, height: 16.0179, color: c.mutedFg);
    void toggle() => setState(() => _open = !_open);
    final header = FocusTap(
      onTap: toggle,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        button: true,
        expanded: _open,
        label: '$title，团队发送${failed.isEmpty ? '' : '，${failed.length} 条发送失败'}',
        hint: _open ? '收起内容' : '展开内容',
        excludeSemantics: true,
        child: _Hover(
          enabled: true,
          builder: (hover) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: toggle,
            child: Container(
              constraints: BoxConstraints(minHeight: 26 * k),
              padding: EdgeInsets.only(left: 4 * k, right: 6 * k),
              decoration: BoxDecoration(
                color: hover ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                children: [
                  // 跟團隊通知卡片的標頭同一個圖示：品牌色薄染的方塊裡一個鈴鐺。
                  Container(
                    width: 18 * k,
                    height: 18 * k,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(5 * k)),
                    child: TapIconView(TapIcon.bellRing, size: 11 * k, color: c.brand),
                  ),
                  SizedBox(width: 8 * k),
                  Expanded(
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: title,
                            style: TapText.sans(11.1429, height: 16.7143, color: c.fg2),
                          ),
                          WidgetSpan(child: SizedBox(width: 6 * k)),
                          TextSpan(text: '团队发送', style: muted),
                          if (failed.isNotEmpty) ...[
                            WidgetSpan(child: SizedBox(width: 6 * k)),
                            TextSpan(
                              text: '${failed.length} 条发送失败',
                              style: muted.copyWith(color: c.destructive),
                            ),
                          ],
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  SizedBox(width: 4 * k),
                  TapIconView(
                    _open ? TapIcon.chevronUp : TapIcon.chevronDown,
                    size: 12 * k,
                    color: hover ? c.fg : c.mutedFg,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return Padding(
      padding: EdgeInsets.only(bottom: 2 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          if (_open)
            Padding(
              padding: EdgeInsets.fromLTRB(4 * k, 2 * k, 0, 4 * k),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: (UiScale.mobileOf(context) ? 220 : 260) * k),
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 6 * k,
                    children: [for (final item in items) _entry(c, item, k)],
                  ),
                ),
              ),
            )
          else
            for (final item in failed) _failedLine(c, item, k),
        ],
      ),
    );
  }

  /// 發送失敗的那一則的原因、可能已寫進一部分的提醒，以及它擋住了哪些（使用者的訊息、後面的團隊通知或任務）；
  /// 按了重發要確認時是確認的話。
  /// 看守通知不能重發（後端一律回 409），只寫要先處理原任務；同一組已有一段寫進 CLI 的寫明為什麼連使用者的訊息也停著。
  String _error(QueuedMessage item) => _confirming == item.id
      ? _confirmRetry
      : [
          if (item.error != null && item.error!.isNotEmpty) item.error!,
          if (item.watchdog) '团队看守通知不会重发，请先查看终端并处理原任务' else if (item.partial) _partialNote,
          if (item.groupStarted && !item.partial) '同一条${teamNoun(item)}的前一段已发送',
          ?blockedText(widget.queue, item),
        ].join('；');

  /// 發送失敗時的「重发」「移除」（要確認時換成「重发」「取消」）；看守通知只有「移除」。
  /// 每顆鍵各有 key：確認時的「重发」是新的一顆，剛出現的 0.6 秒按不下。沒有 key 時 Flutter 沿用同一個位置原本那顆的
  /// State（已經可以按），避免連點兩下誤重發。
  List<Widget> _actions(QueuedMessage item) {
    if (item.state != 'failed') return const [];
    final busy = widget.busy == item.id;
    final remove = _TextAction(
      key: ValueKey('remove:${item.id}'),
      label: '移除',
      onTap: busy ? null : () => widget.onRemove(item),
    );
    if (item.watchdog) return [remove];
    if (_confirming == item.id) {
      return [
        _TextAction(
          key: ValueKey('confirm-retry:${item.id}'),
          label: '重发',
          danger: true,
          onTap: busy
              ? null
              : () {
                  setState(() => _confirming = null);
                  widget.onRetry(item);
                },
        ),
        _TextAction(
          key: ValueKey('confirm-cancel:${item.id}'),
          label: '取消',
          onTap: () => setState(() => _confirming = null),
        ),
      ];
    }
    return [
      _TextAction(
        key: ValueKey('retry:${item.id}'),
        label: '重发',
        onTap: busy ? null : () => item.partial ? setState(() => _confirming = item.id) : widget.onRetry(item),
      ),
      remove,
    ];
  }

  /// 收著時發送失敗的一則：一行內容（放不下的省略），下面寫原因，右邊「重发」「移除」。
  Widget _failedLine(TapColors c, QueuedMessage item, double k) {
    final error = _error(item);
    return Padding(
      padding: EdgeInsets.fromLTRB(30 * k, 0, 0, 2 * k),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(top: 6 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: '${teamNoun(item)}发送失败',
                          style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.destructive),
                        ),
                        WidgetSpan(child: SizedBox(width: 6 * k)),
                        TextSpan(text: item.text.replaceAll('\n', ' ')),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
                  ),
                  if (error.isNotEmpty)
                    Padding(
                      padding: EdgeInsets.only(top: 2 * k),
                      child: Semantics(
                        liveRegion: true,
                        child: Text(error, style: TapText.sans(10.6786, height: 15.484, color: c.destructive)),
                      ),
                    ),
                ],
              ),
            ),
          ),
          SizedBox(width: 8 * k),
          Row(mainAxisSize: MainAxisSize.min, children: _actions(item)),
        ],
      ),
    );
  }

  /// 展開後的一則：上面一行寫種類與走到哪裡（發送失敗時右邊是「重发」「移除」、下面寫原因），下面照 Markdown 畫內容。
  Widget _entry(TapColors c, QueuedMessage item, double k) {
    final state = item.state ?? 'pending';
    final failed = state == 'failed';
    final error = failed ? _error(item) : '';
    final actions = _actions(item);
    return Container(
      padding: EdgeInsets.fromLTRB(10 * k, 6 * k, 6 * k, 8 * k),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${teamNoun(item)} · ${switch (state) {
                    'sending' => '发送中',
                    'failed' => '发送失败',
                    _ => '待发送',
                  }}',
                  style: TapText.sans(
                    10.6786,
                    height: 16.0179,
                    weight: failed ? FontWeight.w500 : FontWeight.w400,
                    color: failed ? c.destructive : c.mutedFg,
                  ),
                ),
              ),
              ...actions,
            ],
          ),
          if (error.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(top: 2 * k),
              child: Semantics(
                liveRegion: true,
                child: Text(error, style: TapText.sans(10.6786, height: 15.484, color: c.destructive)),
              ),
            ),
          SizedBox(height: 4 * k),
          MarkdownView(item.text, fontSize: 11.6071, lineHeight: 1.5, compact: true, color: c.fg2, live: false),
        ],
      ),
    );
  }
}

/// 滑鼠移上去（`.queue-actions button:hover:not(:disabled)`）：淡灰底，字與圖示換成正文色（品牌色的第一顆、紅字的照舊）。
/// 只給滑鼠：觸控點過之後不留著（跟其他按鈕的 `@media (hover: hover)` 一樣）。
class _Hover extends StatefulWidget {
  const _Hover({required this.enabled, required this.builder});

  final bool enabled;
  final Widget Function(bool hover) builder;

  @override
  State<_Hover> createState() => _HoverState();
}

class _HoverState extends State<_Hover> {
  var _over = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
    onEnter: (_) => setState(() => _over = true),
    onExit: (_) => setState(() => _over = false),
    child: widget.builder(_over && widget.enabled && !UiScale.touchOf(context)),
  );
}

/// 一則訊息右邊的圖示鍵（`.queue-actions button`）：30 見方；[size] 是圖示的 CSS 像素。
class _IconAction extends StatelessWidget {
  const _IconAction({required this.icon, required this.label, this.onTap, this.size = 14, this.brand = false});

  final TapIcon icon;
  final String label;
  final VoidCallback? onTap;
  final double size;
  final bool brand;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = onTap != null;
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final side = touch ? 36.0 : 30 * k;
    // 鍵盤：Tab 移得到（停用的移不到）、Enter／空白鍵按下，外框跟著 7 的圓角（`.queue-actions button`）；觸控端熱區擴至 ≥36px。
    return TouchHitPad(
      enabled: touch,
      minWidth: 38,
      minHeight: 38,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusSm * 7 / 8 * k,
        unit: k,
        child: Semantics(
          button: true,
          enabled: enabled,
          label: label,
          excludeSemantics: true,
          child: _Hover(
            enabled: enabled,
            builder: (hover) => GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: Opacity(
                opacity: enabled ? 1 : 0.4,
                child: Container(
                  width: side,
                  height: side,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: hover ? c.muted : null,
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
                  ),
                  child: TapIconView(icon, size: size * k, color: brand ? c.brand : (hover ? c.fg : c.mutedFg)),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 確認重發時的文字鍵（`.queue-actions button.is-text`）。剛出現的 0.6 秒按不下（ArmedButton）。
class _TextAction extends StatefulWidget {
  const _TextAction({super.key, required this.label, this.onTap, this.danger = false});

  final String label;
  final VoidCallback? onTap;
  final bool danger;

  @override
  State<_TextAction> createState() => _TextActionState();
}

class _TextActionState extends State<_TextAction> {
  var _armed = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    if (widget.danger) {
      _timer = Timer(const Duration(milliseconds: 600), () => setState(() => _armed = true));
    } else {
      _armed = true;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.onTap != null && _armed;
    final k = cssPx(context);
    return FocusTap(
      onTap: enabled ? widget.onTap : null,
      radius: TapSizes.radiusSm * 7 / 8 * k,
      unit: k,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: widget.label,
        excludeSemantics: true,
        child: _Hover(
          enabled: enabled,
          builder: (hover) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: enabled ? widget.onTap : null,
            child: Opacity(
              opacity: enabled ? 1 : 0.4,
              child: Container(
                height: 30 * k,
                padding: EdgeInsets.symmetric(horizontal: 8 * k),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: hover ? c.muted : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
                ),
                child: Text(
                  widget.label,
                  style: TapText.sans(11.1429, color: widget.danger ? c.destructive : (hover ? c.fg : c.fg2)),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 可能已寫進一部分的提醒（使用者的訊息與自動訊息同一種寫法）。
const _partialNote = '可能已写入一部分，请先查看终端再重发';

/// 可能已寫進一部分、按了重發時的確認。
const _confirmRetry = '可能已写入一部分，重发可能使 CLI 重复执行同一操作。确定重发？';
