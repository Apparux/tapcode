// 「改动」裡逐行的評論。對應 web/src/DiffNotes.tsx（NoteCard、NoteEditor、NotesTray）與 styles.css 的 .diff-note、
// .diff-note-editor、.diff-notes-loose、.notes-tray：
// - 評論掛在那一行下面、跟程式碼對齊（左邊讓開行號欄 3.4em），介面字型，左邊一條品牌色線；右邊是編輯與刪除。
// - 寫評論的框：兩行高的輸入框，下面一列「只引用行号」（新評論才有）、取消、添加评论（改已有的寫「保存」）。⌘／Ctrl＋Enter
//   存，Esc 收起。
// - 面板底部一列：「N 条评论」與「放进输入卡」；點數字往上展開清單（點一條打開那個檔案，可以刪掉、全部删除）。
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../logic/diff_comments.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TapButton, TapTextButton, TouchHitPad, mix;
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';
import 'approval.dart' show NoteField;
import 'inspector_parts.dart' show InspIconButton;

/// 行號欄的寬度（3.4em，字是 12×縮放）：評論從它右邊開始。
const _gutter = 3.4 * 11.1429;

/// 掛在 diff 某一行下面的評論；[where] 是對不上原本那一行時寫的位置與內容。
class NoteCard extends StatelessWidget {
  const NoteCard({
    super.key,
    required this.comment,
    required this.onEdit,
    required this.onDelete,
    this.where = false,
    this.loose = false,
  });

  final DiffComment comment;
  final bool where;

  /// 列在 diff 下面（不讓開行號欄、沒有外距）。
  final bool loose;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final small = TapText.sans(10.6786, height: 16, color: c.mutedFg);
    final code = comment.code.trim();
    return Container(
      margin: loose ? null : EdgeInsets.fromLTRB(_gutter, 4 * k, 8 * k, 6 * k),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: c.bg,
        border: Border.all(color: mix(c.brand, 0.25, c.border), width: 1 * k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      // 左邊 3 寬的品牌色線：圓角的框四邊不能不同色，另外疊一條蓋住左邊的框線。
      child: Stack(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(10 * k, 5 * k, 2 * k, 5 * k),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 4 * k),
                  child: TapIconView(TapIcon.messageSquare, size: 13 * k, color: c.brand),
                ),
                SizedBox(width: 6 * k),
                Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(top: 2 * k),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (where)
                          Row(
                            children: [
                              Text('L${comment.line}${comment.removed ? '（改动前）' : ''}', style: small),
                              if (code.isNotEmpty) ...[
                                SizedBox(width: 6 * k),
                                Flexible(
                                  child: Text(
                                    code,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TapText.mono(10.6786, height: 16, color: c.mutedFg),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        if (comment.by != null)
                          Padding(
                            padding: EdgeInsets.only(bottom: 2 * k),
                            child: Text(
                              comment.by!,
                              style: TapText.sans(10.6786, height: 16, weight: FontWeight.w600, color: c.brand),
                            ),
                          ),
                        Text(comment.note, style: TapText.sans(11.6071, height: 17.4107, color: c.fg)),
                      ],
                    ),
                  ),
                ),
                SizedBox(width: 6 * k),
                SelectionContainer.disabled(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TouchHitPad(
                        enabled: UiScale.touchOf(context),
                        minWidth: 36,
                        minHeight: 36,
                        child: InspIconButton(
                          icon: TapIcon.pencil,
                          label: '编辑评论',
                          small: true,
                          size: 13,
                          onTap: onEdit,
                        ),
                      ),
                      SizedBox(width: 6 * k),
                      TouchHitPad(
                        enabled: UiScale.touchOf(context),
                        minWidth: 36,
                        minHeight: 36,
                        child: InspIconButton(
                          icon: TapIcon.trash2,
                          label: '删除评论',
                          small: true,
                          size: 13,
                          onTap: onDelete,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Positioned(
            left: -1 * k,
            top: -1 * k,
            bottom: -1 * k,
            width: 3 * k,
            child: ColoredBox(color: c.brand),
          ),
        ],
      ),
    );
  }
}

/// 在某一行寫評論（或改已有的）：⌘／Ctrl＋Enter 存，Esc 收起（不往外傳，免得順便收起面板）。[onReference]：不寫評論，
/// 只把「檔案:行號」放進輸入卡。
class NoteEditor extends StatefulWidget {
  const NoteEditor({
    super.key,
    required this.onSave,
    required this.onCancel,
    this.initial = '',
    this.editing = false,
    this.onReference,
    this.onChanged,
    this.autofocus = true,
    this.loose = false,
  });

  final String initial;

  /// 改已有的評論：按鈕寫「保存」。
  final bool editing;
  final ValueChanged<String> onSave;
  final VoidCallback onCancel;
  final VoidCallback? onReference;

  /// 即時回報草稿內容供外層暫存於記憶體。
  final ValueChanged<String>? onChanged;
  final bool autofocus;
  final bool loose;

  @override
  State<NoteEditor> createState() => _NoteEditorState();
}

class _NoteEditorState extends State<NoteEditor> {
  late final _text = TextEditingController(text: widget.initial);

  @override
  void initState() {
    super.initState();
    _text.addListener(_onTextChanged);
  }

  void _onTextChanged() {
    widget.onChanged?.call(_text.text);
    setState(() {});
  }

  @override
  void dispose() {
    _text.removeListener(_onTextChanged);
    _text.dispose();
    super.dispose();
  }

  bool get _ready => _text.text.trim().isNotEmpty;

  void _save() {
    if (_ready) widget.onSave(_text.text);
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return SelectionContainer.disabled(
      child: Padding(
        padding: widget.loose ? EdgeInsets.zero : EdgeInsets.fromLTRB(_gutter, 4 * k, 8 * k, 8 * k),
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.enter, meta: true): _save,
            const SingleActivator(LogicalKeyboardKey.enter, control: true): _save,
            const SingleActivator(LogicalKeyboardKey.escape): widget.onCancel,
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              NoteField(
                controller: _text,
                label: '评论这一行',
                placeholder: '这一行要怎么改，或者想问什么',
                autofocus: widget.autofocus,
                maxLength: 4000,
              ),
              SizedBox(height: 6 * k),
              Row(
                children: [
                  if (widget.onReference != null)
                    TapTextButton(label: '只引用行号', size: 11.6071, height: hitOf(context), onPressed: widget.onReference),
                  const Spacer(),
                  TapButton(label: '取消', small: true, onPressed: widget.onCancel),
                  SizedBox(width: 6 * k),
                  TapButton(
                    label: widget.editing ? '保存' : '添加评论',
                    small: true,
                    primary: true,
                    onPressed: _ready ? _save : null,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 面板底部：攢著幾條評論，「放进输入卡」整理成一段話（見 commentsPrompt）。點數字展開清單：點一條打開那個檔案，也可以
/// 刪掉、全部删除。
class NotesTray extends StatefulWidget {
  const NotesTray({
    super.key,
    required this.comments,
    required this.onOpen,
    required this.onDelete,
    required this.onClear,
    this.onSelect,
    this.onSend,
    this.bottom = 0,
  });

  final List<DiffComment> comments;
  final ValueChanged<String> onOpen;

  /// 點擊某條評論時回傳完整評論（供外層跨範圍切換並捲動錨定至對應行）；未傳時退回 [onOpen]。
  final ValueChanged<DiffComment>? onSelect;
  final ValueChanged<String> onDelete;
  final VoidCallback onClear;

  /// 放進輸入卡；沒有輸入卡（例如會話已經結束）時沒有。
  final VoidCallback? onSend;

  /// 底下讓開的高度（手機的 Home 指示條；下面還有提交區時是 0）。
  final double bottom;

  @override
  State<NotesTray> createState() => _NotesTrayState();
}

class _NotesTrayState extends State<NotesTray> {
  var _open = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final radius = BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k);
    final count = '${widget.comments.length} 条评论';
    return Container(
      padding: EdgeInsets.only(bottom: widget.bottom),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(
          top: BorderSide(color: c.border, width: 1 * k),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_open)
            Container(
              constraints: BoxConstraints(maxHeight: math.min(MediaQuery.sizeOf(context).height * 0.4, 280 * k)),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: c.border, width: 1 * k),
                ),
              ),
              child: Semantics(
                label: '攒着的评论',
                explicitChildNodes: true,
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(6 * k, 6 * k, 6 * k, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final comment in sortComments(widget.comments))
                        _NoteItem(
                          key: ValueKey(comment.id),
                          comment: comment,
                          onOpen: () {
                            setState(() => _open = false);
                            if (widget.onSelect case final onSelect?) {
                              onSelect(comment);
                            } else {
                              widget.onOpen(comment.path);
                            }
                          },
                          onDelete: () => widget.onDelete(comment.id),
                        ),
                      Padding(
                        padding: EdgeInsets.only(bottom: 4 * k),
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: TapTextButton(
                            label: '全部删除',
                            size: 11.1429,
                            height: hitOf(context),
                            color: c.destructive,
                            // 按著時 7% 的紅（`.notes-clear .text-button:active`），不是共用的品牌色薄染。
                            downFill: mix(c.destructive, 0.07, const Color(0x00000000)),
                            onPressed: () {
                              setState(() => _open = false);
                              widget.onClear();
                            },
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
            child: Row(
              children: [
                FocusTap(
                  onTap: () => setState(() => _open = !_open),
                  radius: radius.topLeft.x,
                  unit: k,
                  child: Semantics(
                    container: true,
                    button: true,
                    expanded: _open,
                    label: count,
                    onTap: () => setState(() => _open = !_open),
                    excludeSemantics: true,
                    child: MouseRegion(
                      onEnter: (_) => setState(() => _over = true),
                      onExit: (_) => setState(() => _over = false),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => setState(() => _open = !_open),
                        child: Container(
                          height: hitOf(context),
                          padding: EdgeInsets.symmetric(horizontal: 8 * k),
                          decoration: BoxDecoration(color: _over && !touch ? c.muted : null, borderRadius: radius),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              TapIconView(TapIcon.messageSquare, size: 14 * k, color: c.brand),
                              SizedBox(width: 6 * k),
                              Text(
                                count,
                                style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
                              ),
                              SizedBox(width: 6 * k),
                              TapIconView(
                                _open ? TapIcon.chevronDown : TapIcon.chevronUp,
                                size: 13 * k,
                                stroke: 2,
                                color: c.fg2,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const Spacer(),
                if (widget.onSend != null)
                  TapButton(label: '放进输入卡', small: true, primary: true, onPressed: widget.onSend),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 清單的一條（`.notes-item`）：上面一行等寬小字「檔名:L行號」，下面一行評論（一行，放不下收成省略號）；右邊是刪除。
class _NoteItem extends StatefulWidget {
  const _NoteItem({super.key, required this.comment, required this.onOpen, required this.onDelete});

  final DiffComment comment;
  final VoidCallback onOpen;
  final VoidCallback onDelete;

  @override
  State<_NoteItem> createState() => _NoteItemState();
}

class _NoteItemState extends State<_NoteItem> {
  var _lit = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final comment = widget.comment;
    final name = comment.path.substring(comment.path.lastIndexOf('/') + 1);
    final label = lineLabel(name, comment.line, comment.removed);
    return Row(
      children: [
        Expanded(
          child: FocusTap(
            onTap: widget.onOpen,
            radius: TapSizes.radiusSm * 7 / 8 * k,
            unit: k,
            child: Semantics(
              container: true,
              button: true,
              label: '$label ${comment.by == null ? '' : '${comment.by} '}${comment.note}',
              hint: lineLabel(comment.path, comment.line, comment.removed),
              onTap: widget.onOpen,
              excludeSemantics: true,
              child: MouseRegion(
                onEnter: (_) => setState(() => _lit = !touch),
                onExit: (_) => setState(() => _lit = false),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onOpen,
                  child: Container(
                    padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
                    decoration: BoxDecoration(
                      color: _lit ? c.muted : null,
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.mono(10.2143, height: 15.3214, color: c.mutedFg),
                        ),
                        SizedBox(height: 1 * k),
                        Text.rich(
                          TextSpan(
                            children: [
                              if (comment.by != null)
                                TextSpan(
                                  text: '${comment.by}  ',
                                  style: TapText.sans(
                                    10.6786,
                                    height: 17.4107,
                                    weight: FontWeight.w600,
                                    color: c.brand,
                                  ),
                                ),
                              TextSpan(text: comment.note.replaceAll('\n', ' ')),
                            ],
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(11.6071, height: 17.4107, color: c.fg),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        SizedBox(width: 2 * k),
        TouchHitPad(
          enabled: touch,
          minWidth: 36,
          minHeight: 36,
          child: InspIconButton(icon: TapIcon.x, label: '删除评论', small: true, size: 14, onTap: widget.onDelete),
        ),
      ],
    );
  }
}
