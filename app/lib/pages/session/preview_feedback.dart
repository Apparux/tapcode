// 預覽裡的標注面板：對應 web/src/PreviewFeedback.tsx 的 FeedbackPanel、FeedbackConsent 與 devPreview.css 的 .fb-*、.dev-hint
// （數字照 app/tool/spec/annotate.mjs 量的）。在框裡的網頁上做記號——點元素、框一塊、手繪（標注腳本 bridge/src/tapBridge.ts，
// 由 state/feedback_bridge.dart 跟它說話）——每處寫一句，整理成一段帶著頁面網址（HTML 檔寫路徑）、視口大小、記號的選擇器與位置、
// 畫好記號的截圖與勾選時的頁面報錯的話放進輸入卡（你看過再送）。截圖不必自己截：放進輸入框（手機上按「下一步」）時自動照
// 一張，記號改過就重照；自己截的、上傳的、在圖上標過的不動。
// 三種排法：side 是電腦上預覽右邊的一欄（選記號與寫說明都在這裡）；bar 是窄的時候預覽下面的一條（已標幾處、工具、截圖、
// 下一步）；write 是窄的時候寫說明的那一頁（「返回预览」回去接著標）。草稿存在這台裝置（state/feedback_drafts.dart）。
import 'dart:async';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../logic/preview_feedback.dart';
import '../../state/feedback_bridge.dart';
import '../../state/feedback_drafts.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/icon.dart';
import '../../ui/image_viewer.dart' show showImageViewer;
import '../../ui/key_focus.dart';
import 'image_markup.dart';
import 'inspector_parts.dart' show InspIconButton;

/// 標注面板的排法（PreviewFeedback.tsx 的 layout）。
enum FeedbackLayout { side, bar, write }

/// 記號、編號的紅（marker.ts 的 RED；面板上的編號跟預覽頁上的紅框一樣，對得起來）。
const markRed = Color(0xffe5484d);

/// 比這個窄（CSS 像素）時標注面板放在網頁下面、分兩步（DevPreview.tsx、FileAnnotator.tsx 的 SIDE_PANEL）。
const feedbackSidePanel = 900.0;

/// 「上传截图」叫出的選擇器（測試換成假的）。
@visibleForTesting
Future<({Uint8List bytes, String name})?> Function()? debugPickShot;

Future<({Uint8List bytes, String name})?> _pickShot() async {
  final pick = debugPickShot;
  if (pick != null) return pick();
  final picked = await FilePicker.pickFiles(
    type: FileType.image,
    // iOS 相簿的照片多半是 HEIC：請系統給相容的格式（同「+」的上傳圖片）。
    darwinOptions: const DarwinOptions(assetRepresentationMode: DarwinAssetRepresentationMode.compatible),
  );
  final file = picked.isEmpty ? null : picked.first;
  if (file == null) return null;
  return (bytes: await file.readAsBytes(), name: file.name);
}

/// 三種記號工具（PreviewFeedback.tsx 的 TOOLS）：名稱與圖示。
const _tools = [
  (tool: BridgeTool.element, label: '点元素', icon: TapIcon.mousePointerClick),
  (tool: BridgeTool.region, label: '框一块', icon: TapIcon.squareDashed),
  (tool: BridgeTool.draw, label: '手绘', icon: TapIcon.penLine),
];

/// 正在做的事（PreviewFeedback.tsx 的 busy）。
enum _Busy { capture, send, next }

class FeedbackPanel extends StatefulWidget {
  const FeedbackPanel({
    super.key,
    required this.bridge,
    required this.phone,
    required this.layout,
    required this.onStage,
    required this.onClose,
    required this.onSend,
    this.notice = '',
    this.file,
    this.screen,
    this.backLabel = '返回预览',
    this.showClose = true,
  });

  /// 跟標注腳本說話的那一份（草稿在它的 draft 裡）。
  final FeedbackBridge bridge;

  /// 手機尺寸（電腦上切成手機尺寸看的，手機上也是）：那段話寫「手机尺寸」。
  final bool phone;
  final FeedbackLayout layout;

  /// 開標注時重新載入了：寫明回到了哪一頁。
  final String notice;

  /// 標注的是一個檔案（HTML 產出檔）：那段話寫檔案的路徑，不寫預覽的網址。
  final String? file;

  /// 標注的是 Tap-Code 自己的畫面：那段話寫是哪個畫面。
  final String? screen;

  /// 寫說明那一頁左上角回去的字。
  final String backLabel;

  /// 是否在面板頂欄顯示右側關閉 ×（外層頂欄已有關閉按鈕時可關閉避免重複）。
  final bool showClose;
  final ValueChanged<FeedbackLayout> onStage;
  final VoidCallback onClose;

  /// 放進輸入卡（logic/preview_feedback.dart 的 ComposerFeedback）：放好了傳回 true；放不進去丟錯（訊息寫在面板上）。
  final Future<bool> Function(ComposerFeedback feedback) onSend;

  @override
  State<FeedbackPanel> createState() => _FeedbackPanelState();
}

class _FeedbackPanelState extends State<FeedbackPanel> {
  _Busy? _busy;

  /// 附上頁面報錯：有報錯時預設勾著。
  var _withErrors = true;
  var _error = '';
  late final _note = TextEditingController(text: _draft.draft.note);

  FeedbackBridge get _bridge => widget.bridge;
  FeedbackDraftHandle get _draft => widget.bridge.draft;

  @override
  void initState() {
    super.initState();
    _draft.addListener(_syncNote);
  }

  @override
  void didUpdateWidget(FeedbackPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bridge.draft != _draft) {
      oldWidget.bridge.draft.removeListener(_syncNote);
      _draft.addListener(_syncNote);
      _syncNote();
    }
  }

  @override
  void dispose() {
    _draft.removeListener(_syncNote);
    _note.dispose();
    super.dispose();
  }

  /// 草稿從別處換了（讀回存著的、清空）：輸入框跟著換（打字時兩邊本來就一樣）。
  void _syncNote() {
    final note = _draft.draft.note;
    if (_note.text != note) {
      _note.value = TextEditingValue(
        text: note,
        selection: TextSelection.collapsed(offset: note.length),
      );
    }
  }

  void _set(VoidCallback change) {
    if (mounted) setState(change);
  }

  /// 標好（或取消標注：照原樣）的截圖留下來（自己截的、上傳的，不是自動照的）。
  void _keep(FeedbackShot shot) => _draft.update((current) => current.copyWith(shot: () => shot));

  /// 在圖上標（圖片標注）：完成時留標好的，取消時留原圖。
  Future<void> _mark(Uint8List bytes, String type) async {
    var done = false;
    await showImageMarkup(
      context,
      load: () async => bytes,
      name: 'preview.png',
      onDone: (marked, name, kind) async {
        done = true;
        _keep(FeedbackShot(marked, name: name, type: kind));
      },
    );
    if (!done) _keep(FeedbackShot(bytes, type: type));
  }

  /// 「截图」：照這一屏（記號畫在上面），再在圖上標。
  Future<void> _capture() async {
    _set(() {
      _error = '';
      _busy = _Busy.capture;
    });
    try {
      final shot = await _bridge.capture();
      _set(() => _busy = null);
      if (mounted) await _mark(shot.bytes, shot.type);
    } catch (problem) {
      _set(() {
        _busy = null;
        _error = '${problem is CaptureError ? problem.message : '截图失败'}。可以改成上传截图。';
      });
    }
  }

  /// 「上传截图」：選一張圖，再在圖上標。
  Future<void> _upload() async {
    final picked = await _pickShot();
    if (picked == null || !mounted) return;
    final name = picked.name.toLowerCase();
    final type = name.endsWith('.png')
        ? 'image/png'
        : name.endsWith('.gif')
        ? 'image/gif'
        : name.endsWith('.webp')
        ? 'image/webp'
        : 'image/jpeg';
    await _mark(picked.bytes, type);
  }

  /// 要送的截圖（PreviewFeedback.tsx 的 autoShot）：有自己截的就用它；沒有、或自動照的已經對不上記號時照一張（照不到就不附）。
  Future<FeedbackShot?> _autoShot() async {
    final draft = _draft.draft;
    final shot = draft.shot;
    final signature = markSignature(draft.picks);
    if (shot != null && (shot.auto == null || shot.auto == signature)) return shot;
    if (!_bridge.ready || !draft.picks.any((pick) => pick.live != false)) return shot;
    try {
      final result = await _bridge.capture();
      final next = FeedbackShot(result.bytes, type: result.type, auto: signature);
      _draft.update((current) => current.copyWith(shot: () => next));
      return next;
    } catch (_) {
      return shot;
    }
  }

  Future<void> _next() async {
    _set(() => _busy = _Busy.next);
    await _autoShot();
    _set(() => _busy = null);
    widget.onStage(FeedbackLayout.write);
  }

  List<PageError> get _errors => _withErrors ? _bridge.errors : const [];

  Future<void> _send() async {
    _set(() {
      _error = '';
      _busy = _Busy.send;
    });
    final draft = _draft.draft;
    final text = FeedbackDraft(
      note: draft.note,
      page: _bridge.page,
      picks: draft.picks,
      phone: widget.phone,
      errors: _errors,
      file: widget.file,
      screen: widget.screen,
    );
    // 手機寫說明這一步預覽藏起來了，照不到：用「下一步」時照的。
    final image = widget.layout == FeedbackLayout.write ? draft.shot : await _autoShot();
    var sent = false;
    try {
      sent = await widget.onSend(
        ComposerFeedback(
          image: image?.bytes,
          name: image?.name ?? 'preview.png',
          type: image?.type ?? 'image/png',
          compose: (ref) => feedbackText(text, ref),
        ),
      );
    } catch (problem) {
      _set(() => _error = '$problem');
    }
    _set(() => _busy = null);
    if (sent) {
      _bridge.clear();
      _draft.clear();
    }
  }

  void _clearDraft() {
    _bridge.clear();
    _draft.clear();
  }

  void _undoLastPick() {
    final picks = _draft.draft.picks;
    if (picks.isEmpty) return;
    _bridge.remove(picks.last.index);
  }

  void _previewShot(FeedbackShot shot) {
    unawaited(
      showImageViewer(
        context,
        load: () async => shot.bytes,
        label: '标注好的预览截图',
        onAnnotate: () {
          Navigator.of(context).maybePop();
          unawaited(_mark(shot.bytes, shot.type));
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_bridge, _draft]),
    builder: (context, _) => widget.layout == FeedbackLayout.bar ? _barView(context) : _panelView(context),
  );

  /// 三種工具（點了開，再點一次關；Esc 也關）：一排，開著的那個品牌色薄染；手機那一條只放圖示。
  Widget _toolButton(BuildContext context, ({BridgeTool tool, String label, TapIcon icon}) item, {required bool bar}) {
    final k = cssPx(context);
    final on = _bridge.tool == item.tool;
    return TapButton(
      label: item.label,
      icon: item.icon,
      small: true,
      on: on,
      iconSize: 14 * k,
      iconOnly: bar,
      width: bar ? 40 * k : null,
      height: bar ? 36 * k : null,
      onPressed: () => _bridge.setTool(on ? null : item.tool),
    );
  }

  Widget _captureButton(BuildContext context, {required bool bar}) {
    final k = cssPx(context);
    final shot = _draft.draft.shot;
    return TapButton(
      label: shot != null ? '重新截图' : '截图',
      icon: TapIcon.camera,
      small: true,
      spin: _busy == _Busy.capture,
      iconSize: 14 * k,
      iconOnly: bar,
      width: bar ? 40 * k : null,
      height: bar ? 36 * k : null,
      onPressed: _busy != null ? null : () => unawaited(_capture()),
    );
  }

  /// 手機選記號時底下的一條（`.fb-bar`）：已選幾處（後面接截圖與報錯）、三種工具、截圖、下一步；預覽佔大部分畫面。
  Widget _barView(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final padding = MediaQuery.paddingOf(context);
    final draft = _draft.draft;
    final shot = draft.shot;
    final text = feedbackBarText(
      picks: draft.picks.length,
      ready: _bridge.ready,
      ownShot: shot != null && shot.auto == null,
      errors: _bridge.errors.length,
    );
    final style = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: '标注',
      child: Container(
        padding: EdgeInsets.fromLTRB(
          math.max(10 * k, padding.left),
          8 * k,
          math.max(10 * k, padding.right),
          math.max(8 * k, padding.bottom),
        ),
        decoration: BoxDecoration(
          color: c.bg,
          border: Border(
            top: BorderSide(color: c.border, width: k),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6 * k,
          children: [
            // 獨立狀態行：放寬狀態文案空間不再被按鈕擠壓截斷，右側提供「撤销上一处」。
            Row(
              spacing: 8 * k,
              children: [
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(text: text.count),
                        if (text.more.isNotEmpty) TextSpan(text: ' · ${text.more}'),
                      ],
                    ),
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: style,
                  ),
                ),
                if (draft.picks.isNotEmpty)
                  TapTextButton(
                    label: '撤销上一处',
                    icon: TapIcon.undo2,
                    iconSize: 13 * k,
                    size: 11.2,
                    onPressed: _undoLastPick,
                  ),
              ],
            ),
            Row(
              spacing: 6 * k,
              children: [
                if (_bridge.ready) ...[
                  for (final item in _tools) _toolButton(context, item, bar: true),
                  _captureButton(context, bar: true),
                ],
                const Spacer(),
                TapButton(
                  label: '下一步',
                  small: true,
                  primary: true,
                  spin: _busy == _Busy.next,
                  iconSize: 14 * k,
                  height: 36 * k,
                  trailingIcon: TapIcon.chevronRight,
                  onPressed: _busy != null ? null : () => unawaited(_next()),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 電腦上預覽右邊的一欄（side）、手機寫說明的那一頁（write）：`.fb-panel`。
  Widget _panelView(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final padding = MediaQuery.paddingOf(context);
    final write = widget.layout == FeedbackLayout.write;
    final draft = _draft.draft;
    final picks = draft.picks;
    final missing = picks.where((pick) => pick.live == false).length;
    final hint = TapText.sans(11.6071, height: 11.6071 * 1.55, color: c.mutedFg);
    final errors = _bridge.errors;
    final ready = feedbackReady(
      FeedbackDraft(note: draft.note, page: _bridge.page, picks: picks, phone: widget.phone, errors: _errors),
      shot: draft.shot != null,
    );
    final children = <Widget>[
      _head(context, write: write),
      if (!write && _bridge.ready)
        Row(
          spacing: 6 * k,
          children: [for (final item in _tools) Expanded(child: _toolButton(context, item, bar: false))],
        ),
      if (widget.notice.isNotEmpty) Text(widget.notice, style: hint),
      if (!_bridge.ready && !_bridge.failed)
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: (hint.height! * hint.fontSize! - 14 * k) / 2),
              child: Spinner(size: 14 * k, color: c.mutedFg),
            ),
            Expanded(child: Text('正在连上预览页的标注脚本…', style: hint)),
          ],
        ),
      if (_bridge.failed) Text('预览页没有回应标注脚本（可能不是网页，或页面的安全策略挡住了脚本）。仍然可以上传截图来标。', style: hint.copyWith(color: c.warning)),
      if (_bridge.ready && picks.isEmpty && !write)
        Text('用「点元素」「框一块」「手绘」在预览上做记号，可以做好几个（按 Esc 收起工具），每处写一句；放进输入框时自动附上画好记号的截图。', style: hint),
      if (missing > 0) Text('有 $missing 处在现在这一页找不到了（换了页面或改过结构），说明照样会送出。', style: hint),
      if (picks.isNotEmpty)
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            Row(
              children: [
                Text(
                  '已标 ${picks.length} 处',
                  style: TapText.sans(11.4, weight: FontWeight.w500, color: c.mutedFg),
                ),
                const Spacer(),
                TapTextButton(
                  label: '撤销上一处',
                  icon: TapIcon.undo2,
                  iconSize: 13 * k,
                  size: 11.2,
                  onPressed: _undoLastPick,
                ),
              ],
            ),
            for (final pick in picks)
              _PickRow(
                key: ValueKey(pick.index),
                pick: pick,
                onNote: (text) => _bridge.note(pick.index, text),
                onRemove: () => _bridge.remove(pick.index),
              ),
          ],
        ),
      if (errors.isNotEmpty) _errorsBlock(context, errors),
      _shotBlock(context, write: write),
      LabeledField(
        label: '要改什么',
        controller: _note,
        lines: 3,
        placeholder: '例如：这两个元素间距太大，移动端缩小一半',
        onChanged: (text) => _draft.update((current) => current.copyWith(note: text)),
      ),
      if (_error.isNotEmpty) FormError(_error),
      Row(
        spacing: 12 * k,
        children: [
          if (draft.filled) TapTextButton(label: '清空草稿', onPressed: _clearDraft),
          Expanded(
            child: TapButton(
              label: '放进输入框',
              icon: TapIcon.textCursorInput,
              iconSize: 15 * k,
              primary: true,
              block: true,
              spin: _busy == _Busy.send,
              onPressed: _busy != null || !ready ? null : () => unawaited(_send()),
            ),
          ),
        ],
      ),
    ];
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: '标注',
      child: Container(
        width: widget.layout == FeedbackLayout.side ? 340 * k : null,
        decoration: BoxDecoration(
          color: c.bg,
          border: widget.layout == FeedbackLayout.side
              ? Border(
                  left: BorderSide(color: c.border, width: k),
                )
              : null,
        ),
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(14 * k, 12 * k, 14 * k, math.max(12 * k, padding.bottom)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12 * k, children: children),
        ),
      ),
    );
  }

  /// 上面一列（`.fb-head`）：電腦上是圖示與「标注」，寫說明那一頁是「返回预览」；關閉標注一律在最右邊。
  Widget _head(BuildContext context, {required bool write}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Row(
      spacing: 8 * k,
      children: [
        if (write)
          TapButton(
            label: widget.backLabel,
            icon: TapIcon.arrowLeft,
            small: true,
            iconSize: 14 * k,
            onPressed: () => widget.onStage(FeedbackLayout.bar),
          )
        else ...[
          TapIconView(TapIcon.mousePointerClick, size: 16 * k, color: c.brand),
          ExcludeSemantics(
            child: Text(
              '标注',
              style: TapText.sans(13, height: 19.5, weight: FontWeight.w700, color: c.fg),
            ),
          ),
        ],
        const Spacer(),
        if (widget.showClose && !write) InspIconButton(icon: TapIcon.x, label: '关闭标注', size: 16, onTap: widget.onClose),
      ],
    );
  }

  /// 附上頁面報錯（`.fb-errors`）：勾選一列，底下最近三條（等寬、紅字、一行截斷），更多的寫還有幾條。
  Widget _errorsBlock(BuildContext context, List<PageError> errors) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final shown = errors.length > 3 ? errors.sublist(errors.length - 3) : errors;
    final small = TapText.sans(10.6786, height: 16.0179, color: c.mutedFg);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        CheckLine(
          label: '附上页面报错（${errors.length} 条）',
          checked: _withErrors,
          onChanged: (on) => setState(() => _withErrors = on),
        ),
        if (_withErrors)
          Padding(
            padding: EdgeInsets.only(left: 24 * k),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 3 * k,
              children: [
                for (final item in shown)
                  Text(
                    '${item.text}${item.count > 1 ? '（${item.count} 次）' : ''}',
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.mono(10.6786, height: 16.0179, color: c.destructive),
                  ),
                if (errors.length > 3) Text('还有 ${errors.length - 3} 条，一起附上', style: small),
              ],
            ),
          ),
      ],
    );
  }

  /// 截圖（`.fb-shot`）：有了是那張圖（最高 220、等比放進去）與「再标注」「不要截图」；沒有時「截图」（電腦）與「上传截图」。
  Widget _shotBlock(BuildContext context, {required bool write}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final shot = _draft.draft.shot;
    if (shot != null) {
      final cacheH = (220 * k * MediaQuery.devicePixelRatioOf(context)).round();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          Semantics(
            image: true,
            button: true,
            label: '标注好的预览截图',
            hint: '点击放大查看',
            excludeSemantics: true,
            onTap: () => _previewShot(shot),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _previewShot(shot),
              child: Container(
                constraints: BoxConstraints(maxHeight: 220 * k),
                decoration: BoxDecoration(
                  color: c.muted,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                clipBehavior: Clip.antiAlias,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Image.memory(
                      shot.bytes,
                      fit: BoxFit.contain,
                      cacheHeight: cacheH > 0 ? cacheH : null,
                      gaplessPlayback: true,
                    ),
                    Positioned(
                      right: 8 * k,
                      bottom: 8 * k,
                      child: Container(
                        padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 3 * k),
                        decoration: BoxDecoration(
                          color: const Color(0xb3141413),
                          borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 4 * k,
                          children: [
                            TapIconView(TapIcon.maximize2, size: 11 * k, color: const Color(0xfffafafa)),
                            Text('点击放大', style: TapText.sans(10.2, height: 14, color: const Color(0xfffafafa))),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Row(
            spacing: 12 * k,
            children: [
              TapTextButton(label: '再标注', onPressed: () => unawaited(_mark(shot.bytes, shot.type))),
              TapTextButton(
                label: '不要截图',
                onPressed: () => _draft.update((current) => current.copyWith(shot: () => null)),
              ),
            ],
          ),
        ],
      );
    }
    return Row(
      spacing: 8 * k,
      children: [
        if (!write && _bridge.ready) _captureButton(context, bar: false),
        TapButton(
          label: '上传截图',
          icon: TapIcon.imageUp,
          small: true,
          iconSize: 14 * k,
          onPressed: () => unawaited(_upload()),
        ),
      ],
    );
  }
}

/// 一處記號（`.fb-picks li`）：紅底的編號、元素的選擇器（框與筆跡寫是什麼、在哪個元素裡）、裡面的字、這裡要怎麼改的輸入框、
/// 去掉這一處。在現在這一頁找不到的（換了頁面、改過結構）選擇器與字畫刪除線、淡一點。
class _PickRow extends StatefulWidget {
  const _PickRow({super.key, required this.pick, required this.onNote, required this.onRemove});

  final Pick pick;
  final ValueChanged<String> onNote;
  final VoidCallback onRemove;

  @override
  State<_PickRow> createState() => _PickRowState();
}

class _PickRowState extends State<_PickRow> {
  late final _field = TextEditingController(text: widget.pick.note);
  final _focus = FocusNode(debugLabel: 'fb-pick');

  @override
  void didUpdateWidget(_PickRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 照草稿裡的（去掉前面一處之後，編號往前補，這一列換成下一處的說明）。
    final note = widget.pick.note;
    if (_field.text != note) {
      _field.value = TextEditingValue(
        text: note,
        selection: TextSelection.collapsed(offset: note.length),
      );
    }
  }

  @override
  void dispose() {
    _field.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final pick = widget.pick;
    final gone = pick.live == false;
    final code = TapText.mono(11.1429, height: 16.7143, color: c.fg);
    TextStyle crossed(TextStyle style) => gone ? style.copyWith(decoration: TextDecoration.lineThrough) : style;
    Widget faded(Widget child) => gone ? Opacity(opacity: 0.6, child: child) : child;
    final Widget what;
    if (pick.shown == BridgeTool.element) {
      what = faded(
        Text(pick.selector, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: crossed(code)),
      );
    } else {
      // 框與筆跡：寫是什麼，後面是它所在的元素（淡一點）。
      what = Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        spacing: 6 * k,
        children: [
          Text(
            pick.shown == BridgeTool.region ? '框出的一块' : '画出的地方',
            maxLines: 1,
            softWrap: false,
            style: TapText.sans(11.6071, height: 17.4107, color: c.fg),
          ),
          if (pick.selector.isNotEmpty)
            Flexible(
              child: faded(
                Text(
                  pick.selector,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: crossed(code.copyWith(color: c.mutedFg)),
                ),
              ),
            ),
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8 * k,
      children: [
        Padding(
          padding: EdgeInsets.only(top: 2 * k),
          child: MarkNumber(pick.index),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 4 * k,
            children: [
              what,
              if (pick.text.isNotEmpty)
                faded(
                  Text(
                    '「${pick.text}」',
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: crossed(TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                  ),
                ),
              // 「这里要怎么改」（`.fb-pick input`）：跟其他文字欄位同一種（`.input-label input`）。
              Semantics(
                label: '第 ${pick.index} 处要怎么改',
                textField: true,
                child: FieldBox(
                  controller: _field,
                  focus: _focus,
                  placeholder: '这里要怎么改（可不填）',
                  onChanged: widget.onNote,
                ),
              ),
            ],
          ),
        ),
        InspIconButton(icon: TapIcon.trash2, label: '去掉第 ${pick.index} 处', size: 14, onTap: widget.onRemove),
      ],
    );
  }
}

/// 記號的編號（`.fb-n`）：紅底白字的小圓角，跟預覽頁上的紅框編號一樣。字是固定的 12（不跟著字號）。
class MarkNumber extends StatelessWidget {
  const MarkNumber(this.index, {super.key});

  final int index;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Container(
      constraints: BoxConstraints(minWidth: 20 * k),
      height: 20 * k,
      padding: EdgeInsets.symmetric(horizontal: 5 * k),
      alignment: Alignment.center,
      decoration: BoxDecoration(color: markRed, borderRadius: BorderRadius.circular(10 * k)),
      child: Text(
        '$index',
        style: TapText.sans(12 * k, height: 18 * k, weight: FontWeight.w600, color: const Color(0xffffffff)),
      ),
    );
  }
}

/// 勾選一列（`.fb-remember`）：瀏覽器原生的核取框（13 見方，外距 3 3 3 4），右邊一段說明（13×縮放、行高 1.5，次要字色），
/// 整列點了都能切換。
class CheckLine extends StatelessWidget {
  const CheckLine({super.key, required this.label, required this.checked, required this.onChanged});

  final String label;
  final bool checked;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      container: true,
      checked: checked,
      label: label,
      onTap: () => onChanged(!checked),
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onChanged(!checked),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(4 * k, 3 * k, 3 * k, 3 * k),
              child: TapCheckBox(checked: checked, size: 13),
            ),
            SizedBox(width: 8 * k),
            Expanded(
              child: Text(label, style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
            ),
          ],
        ),
      ),
    );
  }
}

/// 開標注前的說明卡（PreviewFeedback.tsx 的 FeedbackConsent、`.fb-consent`）：蓋在預覽中間，說清楚會發生什麼；可以記住這個
/// 專案（之後打開預覽就載入，不必再重新載入）。
class FeedbackConsent extends StatefulWidget {
  const FeedbackConsent({super.key, required this.remember, required this.onAccept, required this.onCancel});

  /// 有專案時可以勾「这个项目以后打开预览时就加载」；勾了按「开启标注」時記住（[remember] 是記下來的那一下）。
  final ValueChanged<bool>? remember;
  final VoidCallback onAccept;
  final VoidCallback onCancel;

  @override
  State<FeedbackConsent> createState() => _FeedbackConsentState();
}

class _FeedbackConsentState extends State<FeedbackConsent> {
  var _remember = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final remember = widget.remember;
    return LayoutBuilder(
      builder: (context, box) => Center(
        child: Semantics(
          container: true,
          explicitChildNodes: true,
          label: '开启标注',
          child: Container(
            width: math.min(380 * k, box.maxWidth - 32 * k),
            padding: EdgeInsets.all(20 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
              boxShadow: scaledShadows(theme.shadows.shadowOverlay, k),
            ).withInset(scaledShadows(theme.shadows.overlayInset, k)),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10 * k,
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: TapIconView(TapIcon.shieldCheck, size: 20 * k, color: c.brand),
                ),
                Text(
                  '在预览里标注',
                  style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w700, color: c.fg),
                ),
                Text(
                  '开启后会重新载入预览（回到刚才打开的那一页），页面里会加一段 Tap-Code 的标注脚本：你点选的元素和截图只传回这个页面，预览页拿不到你的登录。',
                  style: TapText.sans(12.0714, height: 19.3143, color: c.fg2),
                ),
                if (remember != null)
                  CheckLine(
                    label: '这个项目以后打开预览时就加载，标注不必再重新载入',
                    checked: _remember,
                    onChanged: (on) => setState(() => _remember = on),
                  ),
                Row(
                  spacing: 8 * k,
                  children: [
                    TapButton(
                      label: '开启标注',
                      primary: true,
                      onPressed: () {
                        if (_remember) remember?.call(true);
                        widget.onAccept();
                      },
                    ),
                    TapButton(label: '取消', onPressed: widget.onCancel),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 第一次打開預覽時「标注」下面冒出的一句說明（`.dev-hint`）：panelBg 底、1px border、fg 字，右邊「知道了」（品牌色、600）。
class AnnotateHint extends StatelessWidget {
  const AnnotateHint({super.key, required this.onDismiss});

  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final width = MediaQuery.sizeOf(context).width;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        constraints: BoxConstraints(maxWidth: math.min(320 * k, width * 0.8)),
        padding: EdgeInsets.fromLTRB(12 * k, 8 * k, 10 * k, 8 * k),
        decoration: BoxDecoration(
          color: c.panelBg,
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          boxShadow: scaledShadows(theme.shadows.shadowFloat, k),
        ).withInset(scaledShadows(theme.shadows.floatInset, k)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 8 * k,
          children: [
            Flexible(
              child: Text('标注页面：点选元素、截图画圈，写好放进输入框', style: TapText.sans(11.6071, height: 16.8304, color: c.fg)),
            ),
            _HintButton(onTap: onDismiss),
          ],
        ),
      ),
    );
  }
}

/// 說明裡的「知道了」（`.dev-hint .text-button`）：品牌色字、600、加底線，至少 --hit 高、左右 8；按著時品牌色薄染。
class _HintButton extends StatefulWidget {
  const _HintButton({required this.onTap});

  final VoidCallback onTap;

  @override
  State<_HintButton> createState() => _HintButtonState();
}

class _HintButtonState extends State<_HintButton> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * 7 / 8 * k,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        button: true,
        container: true,
        label: '知道了',
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _down = true),
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: hitOf(context)),
            padding: EdgeInsets.symmetric(horizontal: 8 * k),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: _down ? c.brandSoft : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
            ),
            child: Text(
              '知道了',
              style: TapText.sans(
                12.0714,
                height: 12.0714 * 1.45,
                weight: FontWeight.w600,
                color: c.brand,
              ).copyWith(decoration: TextDecoration.underline, decorationColor: c.brand),
            ),
          ),
        ),
      ),
    );
  }
}
