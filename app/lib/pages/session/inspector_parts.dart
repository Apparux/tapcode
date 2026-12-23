// 右側欄各分頁共用的小零件。對應 web/src/ChangesPanel.tsx 的 Stat、ReviewBox、KIND_MARK、splitPath，CommitBox.tsx 的
// IncludeBox，與 styles.css 的 .icon-button（`.is-small`）、.change-kind、.change-stat、.changes-file、.changes-empty，
// inspector.css 的 .review-check、.review-box，git.css 的 .commit-check、.commit-box-mark。
// 字級照觸控的寫（電腦上整個畫面放大 14/13 之後剛好）；網頁端寫死的 CSS 像素照 [cssPx]（電腦上乘 desktopPx）。
import 'package:flutter/widgets.dart';

import '../../logic/git.dart' show GitFile;
import '../../logic/paths.dart' show lastSeparatorIndex;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner, mix;
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/theme_part.dart';
import '../../ui/ui_scale.dart';

/// 路徑拆成檔名與所在的目錄。
({String name, String dir}) splitPath(String path) {
  final slash = lastSeparatorIndex(path);
  return slash < 0 ? (name: path, dir: '') : (name: path.substring(slash + 1), dir: path.substring(0, slash));
}

/// 改動的種類寫成一個字（`KIND_MARK`）與它的說明（`KIND_LABEL`）。
const kindMark = {'added': 'A', 'modified': 'M', 'deleted': 'D', 'renamed': 'R', 'untracked': '?', 'conflicted': 'U'};
const kindLabel = {
  'added': '新增',
  'modified': '修改',
  'deleted': '删除',
  'renamed': '改名',
  'untracked': '新文件（未加入 git）',
  'conflicted': '冲突',
};

/// 時刻寫成 06:32（網頁端 ChangesPanel 的 clock：照這台裝置的時區）。
String clockOf(int? at) {
  if (at == null || at == 0) return '';
  final time = DateTime.fromMillisecondsSinceEpoch(at);
  return '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
}

/// 只有圖示的按鈕（`.icon-button`）：觸控 31.6 見方（`--hit`）、滑鼠 32；`small` 是 `.is-small`（26 見方、圓角 6）。按著
/// （與滑鼠移上去）時淡灰底、圖示換主要字色；按不下時淡到 0.4。
class InspIconButton extends StatefulWidget {
  const InspIconButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.small = false,
    this.size,
    this.width,
    this.height,
    this.color,
    this.busy = false,
    this.on = false,
    this.hint,
  });

  final TapIcon icon;
  final String label;

  /// 無障礙的說明（名稱之後念；派工列的收起：「隐藏这个会话，可以在「已隐藏」里找回」）。
  final String? hint;

  /// 是 null 時按不下。
  final VoidCallback? onTap;
  final bool small;

  /// 圖示的大小（CSS 像素）：預設一般 18、小的 15。
  final double? size;

  /// 點擊範圍（CSS 像素）；沒給照 `--hit` 或 26。
  final double? width;
  final double? height;
  final Color? color;

  /// 轉圈（「重新读取」）。
  final bool busy;

  /// 按下的樣子（左右對照開著：淡品牌底、品牌色）。
  final bool on;

  @override
  State<InspIconButton> createState() => _InspIconButtonState();
}

class _InspIconButtonState extends State<InspIconButton> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final enabled = widget.onTap != null;
    final lit = enabled && (_down || (_over && !UiScale.touchOf(context)));
    final side = widget.small ? 26 * k : hitOf(context);
    final icon = (widget.size ?? (widget.small ? 15 : 18)) * k;
    final color = widget.on ? c.brand : (lit ? c.fg : (widget.color ?? c.mutedFg));
    return FocusTap(
      onTap: widget.onTap,
      radius: (widget.small ? TapSizes.radiusXs * 6 / 5 : TapSizes.radiusSm) * k,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: widget.label,
        hint: widget.hint,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.onTap,
            child: Opacity(
              opacity: enabled ? 1 : 0.4,
              // 主題的掛勾樣式（`[data-part="icon-button"]`）：底、圓角、圖示的顏色。
              child: PartIconBox(
                width: widget.width == null ? side : widget.width! * k,
                height: widget.height == null ? side : widget.height! * k,
                radius: BorderRadius.circular((widget.small ? TapSizes.radiusXs * 6 / 5 : TapSizes.radiusSm) * k),
                color: widget.on ? c.brandSoft : (lit ? c.muted : null),
                ink: color,
                hover: _over && !UiScale.touchOf(context),
                active: _down,
                disabled: !enabled,
                scale: k,
                builder: (ink) =>
                    widget.busy ? Spinner(size: icon, color: ink) : TapIconView(widget.icon, size: icon, color: ink),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 改動的種類（`.change-kind`）：16 寬、等寬 600 的一個字；新增綠、修改偏橘的字色、刪除與衝突紅、改名品牌色。
class ChangeKindMark extends StatelessWidget {
  const ChangeKindMark(this.kind, {super.key});

  final String kind;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final color = switch (kind) {
      'added' || 'untracked' => c.success,
      'modified' => mix(c.warning, 0.62, c.fg),
      'deleted' || 'conflicted' => c.destructive,
      'renamed' => c.brand,
      _ => c.mutedFg,
    };
    return SizedBox(
      width: 16 * cssPx(context),
      child: Text(
        kindMark[kind] ?? 'M',
        textAlign: TextAlign.center,
        style: TapText.mono(10.6786, weight: FontWeight.w600, color: color),
      ),
    );
  }
}

/// 增刪行數（`.change-stat`）：+N 綠、−M 紅（500），間隔 6；是 0 的不寫。
class ChangeStat extends StatelessWidget {
  const ChangeStat({super.key, required this.added, required this.removed, this.size = 11.1429});

  final int added;
  final int removed;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final style = TapText.sans(size, height: size * 1.5, weight: FontWeight.w500);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (added > 0) Text('+$added', style: style.copyWith(color: c.success)),
        if (added > 0 && removed > 0) SizedBox(width: 6 * cssPx(context)),
        if (removed > 0) Text('−$removed', style: style.copyWith(color: c.destructive)),
      ],
    );
  }
}

/// 檔名與所在的目錄（`.changes-file`）：檔名 13（500，放不下時省略），底下一行目錄（11 的等寬字、說明灰）。
class FileLabel extends StatelessWidget {
  const FileLabel({super.key, required this.path, this.color, this.showDir = true});

  final String path;

  /// 檔名的顏色（衝突的檔案是紅的）。
  final Color? color;
  final bool showDir;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final parts = splitPath(path);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          parts.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: color ?? c.fg),
        ),
        if (showDir && parts.dir.isNotEmpty) ...[
          SizedBox(height: 1 * cssPx(context)),
          Text(
            parts.dir,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TapText.mono(10.2143, height: 11, color: c.mutedFg),
          ),
        ],
      ],
    );
  }
}

/// 清單裡的說明（`.changes-empty`）：說明灰、12.5、行高 1.7，上下 18、左右 8。[action] 是接在後面的「重试」。
class EmptyNote extends StatelessWidget {
  const EmptyNote(this.text, {super.key, this.action});

  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = TapText.sans(11.6071, height: 11.6071 * 1.7, color: c.mutedFg);
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 18 * k, horizontal: 8 * k),
      child: action == null
          ? Text(text, style: style)
          : Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(text, style: style),
                SizedBox(width: 8 * k),
                action!,
              ],
            ),
    );
  }
}

/// 勾選框（`.commit-box-mark`、`.review-box`）：15 見方、圓角 4、1.5 的框；勾上時實心品牌色、白色的勾，一部分勾上時是一道
/// 短橫線。
class CheckMark extends StatelessWidget {
  const CheckMark({super.key, required this.state, this.hover = false});

  /// true 是勾上，null 是一部分，false 是沒勾。
  final bool? state;
  final bool hover;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final filled = state != false;
    return AnimatedContainer(
      duration: TapMotion.fast,
      width: 15 * k,
      height: 15 * k,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: filled ? c.brandFill : c.bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusXs * 4 / 5 * k),
        border: Border.all(
          color: filled ? (hover ? c.brand : c.brandFill) : (hover ? c.mutedFg : c.borderStrong),
          width: 1.5 * k,
        ),
      ),
      child: state == true
          ? TapIconView(TapIcon.check, size: 11 * k, stroke: 3, color: c.brandFg)
          : state == null
          ? Container(
              width: 7 * k,
              height: 2 * k,
              decoration: BoxDecoration(color: c.brandFg, borderRadius: BorderRadius.circular(1 * k)),
            )
          : null,
    );
  }
}

/// 要不要提交的勾選框（`.commit-check`）：點擊區比框大（觸控 40×44，摘要列那一個 40×36；滑鼠 30×32 與 28×28）。
class IncludeBox extends StatefulWidget {
  const IncludeBox({
    super.key,
    required this.state,
    required this.label,
    required this.onToggle,
    this.summary = false,
    this.disabled = false,
  });

  /// true 全部、null 一部分、false 沒有。
  final bool? state;
  final String label;
  final VoidCallback onToggle;

  /// 摘要列上的那一個（「全部提交」）。
  final bool summary;
  final bool disabled;

  @override
  State<IncludeBox> createState() => _IncludeBoxState();
}

class _IncludeBoxState extends State<IncludeBox> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final width = touch ? 40.0 : (widget.summary ? 28 : 30) * k;
    final height = touch ? (widget.summary ? 36.0 : 44.0) : (widget.summary ? 28 : 32) * k;
    return FocusTap(
      onTap: widget.disabled ? null : widget.onToggle,
      radius: TapSizes.radiusSm * 7 / 8 * k,
      unit: k,
      child: Semantics(
        container: true,
        checked: widget.state == true,
        mixed: widget.state == null,
        enabled: !widget.disabled,
        label: widget.label,
        onTap: widget.disabled ? null : widget.onToggle,
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.disabled ? null : widget.onToggle,
            child: Opacity(
              opacity: widget.disabled ? 0.35 : 1,
              child: SizedBox(
                width: width,
                height: height,
                child: Center(
                  child: CheckMark(state: widget.state, hover: _over && !touch && !widget.disabled),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 「已看」的勾選框（`.review-check`）：實心藍只給勾上的狀態；[text] 是旁邊寫的「已看」（看 diff 時的標題列）。
class ReviewBox extends StatefulWidget {
  const ReviewBox({super.key, required this.checked, required this.label, required this.onToggle, this.text});

  final bool checked;
  final String label;
  final VoidCallback onToggle;
  final String? text;

  @override
  State<ReviewBox> createState() => _ReviewBoxState();
}

class _ReviewBoxState extends State<ReviewBox> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final hit = hitOf(context);
    final lit = _over && !touch;
    return FocusTap(
      onTap: widget.onToggle,
      radius: TapSizes.radiusSm * 7 / 8 * k,
      unit: k,
      child: Semantics(
        container: true,
        checked: widget.checked,
        label: widget.label,
        onTap: widget.onToggle,
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onToggle,
            child: Container(
              height: hit,
              constraints: BoxConstraints(minWidth: hit),
              padding: widget.text == null ? null : EdgeInsets.only(left: 7 * k, right: 8 * k),
              decoration: BoxDecoration(
                color: lit ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  CheckMark(state: widget.checked, hover: lit),
                  if (widget.text != null) ...[
                    SizedBox(width: 6 * k),
                    Text(
                      widget.text!,
                      style: TapText.sans(
                        11.6071,
                        height: 17.4107,
                        color: widget.checked || lit ? (lit ? c.fg : c.fg2) : c.mutedFg,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一個 GitFile 要記「已看」時的樣子。
({String path, String? kind, int added, int removed}) reviewFileOf(GitFile file) =>
    (path: file.path, kind: file.kind, added: file.added, removed: file.removed);
