// 輸入卡的輸入框裡的上傳小膠囊（網頁端 web/src/ComposerField.tsx 的 PillView 與 styles.css 的 .composer-pill）：圖片是縮圖加
// 「图片 1」，其他檔案是檔案圖示加檔名。輸入框裡的字跟草稿怎麼互換見 lib/logic/pill_field.dart：每顆小膠囊是一個字元，這裡
// 把那個字元畫成行內的元件（WidgetSpan）。點了（按下時不移動游標、不搶焦點）交給輸入卡打開它的選單（標注、移除）。
// 數字照網頁端量的（app/tool/spec/measure.mjs 的 pill 情境，402 寬的手機，介面縮放 13/14）：高 18.57、圓角 6、左右留 2 與 6
// （檔案 5 與 6）、縮圖 14.86 見方、字 11.61、行高 1；跟旁邊的字隔 1。小膠囊比字的基線低 3.71（`vertical-align`）：圖片的縮圖
// 底邊、檔案的圖示底邊在基線下 3.71，所以兩種小膠囊的上緣差 0.93。
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../logic/composer.dart' show Pill, withoutRange;
import '../../logic/keys.dart' show insertedText;
import '../../logic/pill_field.dart';
import '../../platform/paste_files.dart';
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/context_menu.dart' show MenuEntry, showContextMenu;
import '../../ui/controls.dart' show TouchHitPad, mix;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/theme_surface.dart';
import '../../ui/ui_scale.dart';

/// 手機的介面縮放（網頁端的 `--u`：基準字號 13 ÷ 14）。電腦上整個畫面放大 14/13，剛好是網頁端的 1。
const _u = 13 / 14;

/// 畫一顆小膠囊：[index] 是它在輸入框裡的位置，[selected] 是選取範圍整個蓋到它。
typedef PillBuilder = Widget Function(Pill pill, int index, bool selected);

/// 輸入框的控制器：字裡的小膠囊字元畫成 [pillBuilder] 給的元件，其他照預設（組字中的那一段加底線）。
class PillFieldController extends TextEditingController {
  PillFieldController(this.codes);

  final PillCodes codes;

  /// 輸入卡每次重畫時換上（縮圖讀到了、選取變了都要重畫小膠囊）。
  PillBuilder? pillBuilder;

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    final builder = pillBuilder;
    final text = this.text;
    final pills = builder == null ? const <({int index, Pill pill})>[] : codes.pillsIn(text);
    if (pills.isEmpty) return super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    final composing = withComposing && value.isComposingRangeValid ? value.composing : TextRange.empty;
    // 組字中的那一段加底線（TextEditingController 預設的畫法）。
    final underline =
        style?.merge(const TextStyle(decoration: TextDecoration.underline)) ??
        const TextStyle(decoration: TextDecoration.underline);
    final children = <InlineSpan>[];
    void plain(int from, int to) {
      if (from >= to) return;
      if (!composing.isValid || composing.end <= from || composing.start >= to) {
        children.add(TextSpan(text: text.substring(from, to)));
        return;
      }
      final start = math.max(from, composing.start);
      final end = math.min(to, composing.end);
      if (from < start) children.add(TextSpan(text: text.substring(from, start)));
      children.add(TextSpan(text: text.substring(start, end), style: underline));
      if (end < to) children.add(TextSpan(text: text.substring(end, to)));
    }

    final selection = this.selection;
    var at = 0;
    for (final (:index, :pill) in pills) {
      plain(at, index);
      final selected = selection.isValid && !selection.isCollapsed && selection.start <= index && index < selection.end;
      children.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.baseline,
          baseline: TextBaseline.alphabetic,
          child: builder!(pill, index, selected),
        ),
      );
      at = index + 1;
    }
    plain(at, text.length);
    return TextSpan(style: style, children: children);
  }
}

/// 檔案的圖示（ComposerField.tsx 的 FILE_ICON：lucide 的 file-text 少了最上面那一短橫）。
const _fileIcon =
    '<path d="M15 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V7Z"/><path d="M14 2v4a2 2 0 0 0 2 2h4"/>'
    '<path d="M16 13H8"/><path d="M16 17H8"/>';

/// 一顆小膠囊（`.composer-pill`）：縮圖或檔案圖示加名稱，一整塊。按下時不移動游標、不搶走焦點；點了（觸控長按也是）交出它在
/// 畫面上的範圍（全域座標），輸入卡從它下方彈出選單。滑鼠移上去換成按鈕的淡灰底；選取範圍蓋到整顆時淡品牌底。
class ComposerPill extends StatefulWidget {
  const ComposerPill({super.key, required this.pill, this.selected = false, this.image, this.onOpen});

  final Pill pill;
  final bool selected;

  /// 縮圖的內容（圖片才有；還沒讀到或讀不到時畫圖片的圖示）。
  final Uint8List? image;
  final ValueChanged<Rect>? onOpen;

  @override
  State<ComposerPill> createState() => _ComposerPillState();
}

class _ComposerPillState extends State<ComposerPill> {
  var _hover = false;

  void _open() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return;
    widget.onOpen?.call(MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size));
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final pill = widget.pill;
    // 網頁端的固定 CSS 像素：電腦上乘 desktopPx（整個畫面放大過）；跟著 `--u` 縮放的照手機的數字。
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final selected = widget.selected;
    final lit = _hover && !selected && !UiScale.touchOf(context);
    final background = selected ? mix(c.brand, 0.22, c.muted) : (lit ? c.buttonHoverBg : c.muted);
    final edge = selected ? mix(c.brand, 0.55, const Color(0x00000000)) : c.border;
    final color = selected || lit ? c.fg : c.fg2;
    final image = widget.image;
    final thumb = 16 * _u;
    final lead = pill.image
        ? Container(
            width: thumb,
            height: thumb,
            decoration: BoxDecoration(color: c.bg, borderRadius: BorderRadius.circular(4 * px)),
            clipBehavior: Clip.antiAlias,
            alignment: Alignment.center,
            child: image != null
                ? Image(
                    // 照片一張就幾千萬像素：照縮圖的大小解碼（長邊留三倍，`cover` 裁切時短邊照樣夠清楚）。
                    image: ResizeImage(
                      MemoryImage(image),
                      width: (thumb * MediaQuery.devicePixelRatioOf(context) * 3).ceil(),
                      height: (thumb * MediaQuery.devicePixelRatioOf(context) * 3).ceil(),
                      policy: ResizeImagePolicy.fit,
                    ),
                    width: thumb,
                    height: thumb,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                  )
                : TapIconView(TapIcon.image, size: 13 * px, color: c.mutedFg),
          )
        : SvgPicture.string(
            '<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" '
            'stroke="currentColor" stroke-width="${TapIconView.strokeOf(context, 13 * px, null)}" '
            'stroke-linecap="round" stroke-linejoin="round">$_fileIcon</svg>',
            width: 13 * px,
            height: 13 * px,
            theme: SvgTheme(currentColor: c.mutedFg),
          );
    final height = 20 * _u;
    final leadSize = pill.image ? thumb : 13 * px;
    // 基線：頭一個東西（縮圖、圖示）的底邊在字的基線下 4×縮放。
    final baseline = (height - leadSize) / 2 + leadSize - 4 * _u;
    final body = Container(
      height: height,
      constraints: BoxConstraints(maxWidth: 220 * px),
      margin: EdgeInsets.symmetric(horizontal: px),
      padding: EdgeInsets.only(left: (pill.image ? 2 : 5) * px, right: 6 * px),
      // 滑過時的底是 --button-hover-bg（主題包可以是漸層或圖檔，見 ui/theme_surface.dart）。
      decoration: surfaceDecoration(
        context,
        paint: lit ? ThemePaints.of(context).buttonHover : null,
        color: background,
        borderRadius: BorderRadius.circular(6 * px),
      ),
      // 細框是內側的陰影（`box-shadow: inset 0 0 0 1px`）：畫在上面，不佔版面。
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6 * px),
        border: Border.all(color: edge, width: px),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * px,
        children: [
          lead,
          Flexible(
            child: Text(
              pill.label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(12.5 * _u, height: 12.5 * _u, color: color),
            ),
          ),
        ],
      ),
    );
    return Semantics(
      container: true,
      button: true,
      label: pill.image ? '${pill.label}，点击标注或移除' : '${pill.label}，点击移除',
      excludeSemantics: true,
      onTap: _open,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          // 手指或滑鼠放開就打開，不交給輸入框（不移動游標、不收起鍵盤）；觸控長按也打開（網頁端手指放開時沒移動就算點）。
          onTap: _open,
          onLongPress: _open,
          excludeFromSemantics: true,
          child: _FixedBaseline(baseline: baseline, child: body),
        ),
      ),
    );
  }
}

/// 回報固定的基線（從上緣算），讓行內的小膠囊照 CSS 的 `vertical-align` 對齊字的基線。
class _FixedBaseline extends SingleChildRenderObjectWidget {
  const _FixedBaseline({required this.baseline, super.child});

  final double baseline;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderFixedBaseline(baseline);

  @override
  void updateRenderObject(BuildContext context, _RenderFixedBaseline renderObject) => renderObject.baseline = baseline;
}

class _RenderFixedBaseline extends RenderProxyBox {
  _RenderFixedBaseline(this._baseline);

  double _baseline;
  set baseline(double value) {
    if (value == _baseline) return;
    _baseline = value;
    markNeedsLayout();
  }

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) => _baseline;

  @override
  double? computeDryBaseline(BoxConstraints constraints, TextBaseline baseline) => _baseline;
}

/// 手機端輸入卡上方的 36px 附件/圖片橫向預覽條：單擊圖片直接進入標注（非圖片打開選項），右側 `×` 一鍵移除。
class ComposerAttachmentBar extends StatelessWidget {
  const ComposerAttachmentBar({
    super.key,
    required this.pills,
    required this.thumbOf,
    required this.onTap,
    required this.onRemove,
  });

  final List<Pill> pills;
  final Uint8List? Function(String path) thumbOf;
  final void Function(Pill pill, Rect anchor) onTap;
  final ValueChanged<Pill> onRemove;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Container(
      height: 36,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: c.border.withValues(alpha: 0.55))),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            for (final pill in pills)
              _AttachmentStripChip(
                key: ValueKey('att:${pill.from}:${pill.path}'),
                pill: pill,
                image: pill.image ? thumbOf(pill.path) : null,
                onTap: (rect) => onTap(pill, rect),
                onRemove: () => onRemove(pill),
              ),
          ],
        ),
      ),
    );
  }
}

class _AttachmentStripChip extends StatelessWidget {
  const _AttachmentStripChip({
    super.key,
    required this.pill,
    required this.image,
    required this.onTap,
    required this.onRemove,
  });

  final Pill pill;
  final Uint8List? image;
  final ValueChanged<Rect> onTap;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Container(
      height: 28,
      constraints: const BoxConstraints(maxWidth: 180),
      decoration: BoxDecoration(
        color: c.muted,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Builder(
              builder: (chipContext) => FocusTap(
                onTap: () {
                  final box = chipContext.findRenderObject();
                  final rect = box is RenderBox && box.attached && box.hasSize
                      ? MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size)
                      : Rect.zero;
                  onTap(rect);
                },
                radius: TapSizes.radiusSm,
                child: Semantics(
                  container: true,
                  button: true,
                  label: pill.image ? '${pill.label}，点击标注' : pill.label,
                  excludeSemantics: true,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      final box = chipContext.findRenderObject();
                      final rect = box is RenderBox && box.attached && box.hasSize
                          ? MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size)
                          : Rect.zero;
                      onTap(rect);
                    },
                    child: Padding(
                      padding: EdgeInsets.only(left: pill.image ? 3 : 7, right: 4),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 5,
                        children: [
                          if (pill.image)
                            Container(
                              width: 22,
                              height: 22,
                              decoration: BoxDecoration(color: c.bg, borderRadius: BorderRadius.circular(4)),
                              clipBehavior: Clip.antiAlias,
                              alignment: Alignment.center,
                              child: image != null
                                  ? Image(
                                      image: ResizeImage(
                                        MemoryImage(image!),
                                        width: (22 * MediaQuery.devicePixelRatioOf(context) * 3).ceil(),
                                        height: (22 * MediaQuery.devicePixelRatioOf(context) * 3).ceil(),
                                        policy: ResizeImagePolicy.fit,
                                      ),
                                      width: 22,
                                      height: 22,
                                      fit: BoxFit.cover,
                                      gaplessPlayback: true,
                                    )
                                  : TapIconView(TapIcon.image, size: 13, color: c.mutedFg),
                            )
                          else
                            TapIconView(TapIcon.fileText, size: 13, color: c.mutedFg),
                          Flexible(
                            child: Text(
                              pill.label,
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(11.6, height: 15, weight: FontWeight.w500, color: c.fg2),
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
          TouchHitPad(
            minWidth: 32,
            minHeight: 34,
            child: FocusTap(
              onTap: onRemove,
              radius: TapSizes.radiusSm,
              child: Semantics(
                container: true,
                button: true,
                label: '移除 ${pill.label}',
                excludeSemantics: true,
                onTap: onRemove,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onRemove,
                  child: SizedBox(
                    width: 24,
                    height: 28,
                    child: Center(child: TapIconView(TapIcon.x, size: 12.5, color: c.mutedFg)),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 呼叫系統檔案選擇器（支援一次選取多檔）；選圖片時要求 iOS 相簿轉換為相容格式（JPEG），避免 CLI 無法讀取 HEIC。
Future<List<PlatformFile>> pickUploads({required bool images}) => FilePicker.pickFiles(
  type: images ? FileType.image : FileType.any,
  darwinOptions: images
      ? const DarwinOptions(assetRepresentationMode: DarwinAssetRepresentationMode.compatible)
      : const DarwinOptions(),
);

/// 將輸入框控制器的值（含單字元小膠囊碼位）換算回草稿控制器的文字、選取與組字範圍。
TextEditingValue pillFieldToDraftValue(PillCodes codes, TextEditingValue fieldValue) {
  final text = fieldValue.text;
  int at(int offset) => codes.toDraft(text, offset);
  final selection = fieldValue.selection;
  final composing = fieldValue.composing;
  return TextEditingValue(
    text: codes.decode(text),
    selection: selection.isValid
        ? selection.copyWith(baseOffset: at(selection.baseOffset), extentOffset: at(selection.extentOffset))
        : selection,
    composing: composing.isValid ? TextRange(start: at(composing.start), end: at(composing.end)) : composing,
  );
}

/// 將草稿控制器的值（含檔案引用路徑）換算為輸入框控制器的單字元小膠囊碼位、選取與組字範圍。
TextEditingValue draftToPillFieldValue(PillCodes codes, TextEditingValue draftValue) {
  final draft = draftValue.text;
  int at(int offset) => codes.toField(draft, offset);
  final selection = draftValue.selection;
  final composing = draftValue.composing;
  return TextEditingValue(
    text: codes.encode(draft),
    selection: selection.isValid
        ? selection.copyWith(baseOffset: at(selection.baseOffset), extentOffset: at(selection.extentOffset))
        : selection,
    composing: composing.isValid ? TextRange(start: at(composing.start), end: at(composing.end)) : composing,
  );
}

/// 一次多出多個字（貼上、拖入或輸入法整段替換）時，將其中的上傳引用編碼為小膠囊碼位；逐字輸入與組字期間不介入。
class PillTextFormatter extends TextInputFormatter {
  PillTextFormatter(this.codes);

  final PillCodes codes;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    if (newValue.composing.isValid && !newValue.composing.isCollapsed) return newValue;
    final before = oldValue.text;
    final after = newValue.text;
    final shortest = math.min(before.length, after.length);
    var head = 0;
    while (head < shortest && before.codeUnitAt(head) == after.codeUnitAt(head)) {
      head++;
    }
    var tail = 0;
    while (tail < shortest - head &&
        before.codeUnitAt(before.length - 1 - tail) == after.codeUnitAt(after.length - 1 - tail)) {
      tail++;
    }
    final inserted = after.substring(head, after.length - tail);
    if (inserted.isEmpty) return newValue;
    if (!inserted.contains('\r') && inserted.length < 2) return newValue;
    final cleanInserted = inserted.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final encoded = codes.encode(codes.decode(cleanInserted));
    if (encoded == inserted) return newValue;
    final end = after.length - tail;
    final shift = encoded.length - inserted.length;
    int map(int offset) => offset <= head
        ? offset
        : offset >= end
        ? offset + shift
        : head + encoded.length;
    final selection = newValue.selection;
    return TextEditingValue(
      text: after.substring(0, head) + encoded + after.substring(end),
      selection: selection.isValid
          ? selection.copyWith(baseOffset: map(selection.baseOffset), extentOffset: map(selection.extentOffset))
          : selection,
    );
  }
}

/// 退格刪除附件小膠囊時先選中整顆膠囊（高亮確認），再次按退格才刪除，避免誤刪已附加圖片或檔案。
class PillBackspaceGuard extends TextInputFormatter {
  PillBackspaceGuard(this.codes);

  final PillCodes codes;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    if (newValue.composing.isValid && !newValue.composing.isCollapsed) return newValue;
    if (!oldValue.selection.isValid || !oldValue.selection.isCollapsed) return newValue;
    if (!newValue.selection.isValid || !newValue.selection.isCollapsed) return newValue;
    if (newValue.text.length != oldValue.text.length - 1) return newValue;
    final removedAt = newValue.selection.start;
    if (removedAt < 0 || removedAt >= oldValue.text.length) return newValue;
    if (removedAt != oldValue.selection.start - 1) return newValue;
    if (!codes.isPill(oldValue.text.codeUnitAt(removedAt))) return newValue;
    final expected = oldValue.text.substring(0, removedAt) + oldValue.text.substring(removedAt + 1);
    if (expected != newValue.text) return newValue;
    return oldValue.copyWith(
      selection: TextSelection(baseOffset: removedAt, extentOffset: removedAt + 1),
      composing: TextRange.empty,
    );
  }
}

/// 草稿長度上限（依解碼後草稿計算，上傳引用算整條路徑）：超過時不靜默丟棄，交由 [onOverflow] 提示可轉為文本附件。
class DraftLimitFormatter extends TextInputFormatter {
  DraftLimitFormatter(this.codes, this.max, {this.onOverflow});

  final PillCodes codes;
  final int max;
  final ValueChanged<String>? onOverflow;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    if (newValue.composing.isValid && !newValue.composing.isCollapsed) return newValue;
    final decodedNew = codes.decode(newValue.text);
    if (newValue.text.length > max || decodedNew.length > max) {
      final decodedOld = codes.decode(oldValue.text);
      if (decodedOld.length <= max) {
        final overflowText = insertedText(decodedOld, decodedNew);
        onOverflow?.call(overflowText.isNotEmpty ? overflowText : decodedNew);
        return oldValue;
      }
      return newValue;
    }
    return newValue;
  }
}

/// 實體鍵盤 ⌘／Ctrl＋V 與選單列「粘贴」：剪貼簿有需上傳的截圖或檔案時交由 [onPasteFiles] 處理，否則走預設純文字貼上。
class PasteFilesAction extends Action<PasteTextIntent> {
  PasteFilesAction({required this.canPaste, this.onPasteFiles, this.isMounted});

  final bool Function() canPaste;
  final ValueChanged<List<PastedFile>>? onPasteFiles;
  final bool Function()? isMounted;

  @override
  bool isEnabled(PasteTextIntent intent) => callingAction?.isEnabled(intent) ?? true;

  @override
  Object? invoke(PasteTextIntent intent) {
    final fallback = callingAction;
    void plain() => fallback?.invoke(intent);
    final upload = onPasteFiles;
    if (kIsWeb || upload == null || !canPaste()) {
      plain();
      return null;
    }
    PasteFiles.read().then((clip) {
      if (!(isMounted?.call() ?? true)) return;
      final files = clip == null ? const <PastedFile>[] : PasteFiles.filesToUpload(clip);
      if (files.isEmpty) {
        plain();
      } else if (canPaste()) {
        upload(files);
      }
    });
    return null;
  }
}

/// 拷貝或剪下選取範圍：將輸入框中的小膠囊碼位還原為草稿中的檔案引用文字寫入剪貼簿。
void copyPillFieldSelection({required PillFieldController field, required bool cut, required bool canCut}) {
  final value = field.value;
  final selection = value.selection;
  if (!selection.isValid || selection.isCollapsed) return;
  Clipboard.setData(ClipboardData(text: field.codes.decode(selection.textInside(value.text))));
  if (!cut || !canCut) return;
  field.value = TextEditingValue(
    text: selection.textBefore(value.text) + selection.textAfter(value.text),
    selection: TextSelection.collapsed(offset: selection.start),
  );
}

/// 輸入框選字選單：選取含小膠囊時將拷貝／剪切換成引用文字序列化；iOS 系統選單於收檔案時補上「粘贴」。
Widget buildPillFieldContextMenu(
  BuildContext context,
  EditableTextState state, {
  required PillFieldController field,
  required bool canEdit,
  required bool acceptPasteFiles,
}) {
  final value = state.textEditingValue;
  final selection = value.selection;
  final pills =
      selection.isValid && !selection.isCollapsed && field.codes.pillsIn(selection.textInside(value.text)).isNotEmpty;
  if (!pills) {
    if (SystemContextMenu.isSupportedByField(state)) {
      return SystemContextMenu.editableText(
        editableTextState: state,
        items: pillFieldSystemContextMenuItems(state, acceptPasteFiles: acceptPasteFiles && canEdit),
      );
    }
    return CupertinoAdaptiveTextSelectionToolbar.editableText(editableTextState: state);
  }
  return CupertinoAdaptiveTextSelectionToolbar.buttonItems(
    anchors: state.contextMenuAnchors,
    buttonItems: [
      for (final item in state.contextMenuButtonItems)
        switch (item.type) {
          ContextMenuButtonType.copy => item.copyWith(
            onPressed: () {
              copyPillFieldSelection(field: field, cut: false, canCut: canEdit);
              state.hideToolbar(false);
            },
          ),
          ContextMenuButtonType.cut => item.copyWith(
            onPressed: () {
              copyPillFieldSelection(field: field, cut: true, canCut: canEdit);
              state.hideToolbar();
            },
          ),
          _ => item,
        },
    ],
  );
}

/// iOS 系統選單項目：剪貼簿僅有圖片或檔案（無純文字）時補上 `IOSSystemContextMenuItemPaste`。
List<IOSSystemContextMenuItem> pillFieldSystemContextMenuItems(
  EditableTextState state, {
  required bool acceptPasteFiles,
}) {
  final items = SystemContextMenu.getDefaultItems(state);
  if (!acceptPasteFiles || items.any((item) => item is IOSSystemContextMenuItemPaste)) {
    return items;
  }
  final at = items.lastIndexWhere(
    (item) => item is IOSSystemContextMenuItemCopy || item is IOSSystemContextMenuItemCut,
  );
  return [...items]..insert(at + 1, const IOSSystemContextMenuItemPaste());
}

/// 點擊行內小膠囊時於其下方彈出「标注…」（圖片）與「移除图片 N」／「移除文件」選單，不搶輸入框焦點。
void showComposerPillMenu(
  BuildContext context, {
  required Pill pill,
  required Rect anchor,
  VoidCallback? onAnnotate,
  required VoidCallback onRemove,
}) {
  final overlay = Overlay.of(context).context.findRenderObject();
  if (overlay is! RenderBox) return;
  final rect = MatrixUtils.transformRect(overlay.getTransformTo(null)..invert(), anchor);
  showContextMenu(
    context,
    x: rect.left,
    y: rect.bottom + 4,
    flipY: rect.top - 4,
    dropdown: true,
    keepFocus: true,
    items: [
      if (pill.image && onAnnotate != null)
        MenuEntry(id: 'markup', label: '标注…', icon: TapIcon.penLine, run: onAnnotate),
      MenuEntry(id: 'remove', label: pill.image ? '移除${pill.label}' : '移除文件', icon: TapIcon.x, run: onRemove),
    ],
  );
}

/// 從草稿控制器移除指定的小膠囊引用（連同其後一個空白）。
void removePillFromController(TextEditingController controller, Pill pill) {
  final current = controller.text;
  final at = pill.to <= current.length && current.substring(pill.from, pill.to) == pill.ref
      ? pill.from
      : current.indexOf(pill.ref);
  if (at < 0) return;
  final next = withoutRange(current, at, at + pill.ref.length);
  controller.value = TextEditingValue(
    text: next,
    selection: TextSelection.collapsed(offset: math.min(at, next.length)),
  );
}
