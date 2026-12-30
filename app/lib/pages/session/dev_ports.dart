// 「预览开发服务器」那一層（頂欄「⋯」裡的下一層）：列出會話開著的連接埠（程序樹裡正在聽的），「其他端口…」在選單裡的
// 下一層輸入本機的連接埠，不另外彈出面板。對應 web/src/devPortLevel.tsx 與 devPortLevel.css、menuLevel.css 的
// `.menu.is-nested`（推進下一層時選單寬 min(300, 畫面寬 − 24)）、`.context-lead`；數字照網頁端量的
// （app/tool/spec/measure.mjs 的 status-devport* 情境）。電腦版狀態列的 `:5173`（[DevPortChip]，devPreview.css 的
// `.status-dev`）好幾個連接埠時從它下面冒出同一層（DevPreview.tsx 的 DevPortMenu，devpreview 情境的 `PORTS=`、`STEP=menu`）。
// 選了連接埠之後打開預覽頁（dev_preview.dart，DevPreview.tsx 的 DevViewer）：網頁端的預覽一律畫在 Tap-Code 頁面裡的框
// （iframe），後端只讓框裡打開（devproxy.rs 的 `embedded`），系統瀏覽器直接打開會得到「只能在 Tap-Code 里打开」，所以不改用
// 系統瀏覽器。
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import '../../api/models.dart' show DevPort;
import '../../logic/dev_ports.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/drop_menu.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/menu_focus.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';

/// 推進去的那一層的內容寬（`.menu.is-nested` 的 300 扣掉內距 4 與框 1，左右各一）；都是網頁端的 CSS 像素，電腦上照
/// cssPx 換算（選單的內距與框在 drop_menu.dart 也照它換算）。
double _nestedWidth(BuildContext context) {
  final touch = UiScale.touchOf(context);
  final px = cssPx(context);
  return math.min((touch ? 252.0 : 284.0) * px, MediaQuery.sizeOf(context).width - 24 * px) - 9 * px;
}

/// 「预览开发服务器」那一層：[ports] 是會話開著的連接埠（會話結束了就沒有），選了一個（或「其他端口…」裡輸入的）交給
/// [onOpen]，選單先收起。
DropLevel devPortLevel(List<DevPort> ports, ValueChanged<int> onOpen) => DropLevel(
  title: '预览开发服务器',
  builder: (context, levels) =>
      SizedBox(width: _nestedWidth(context), child: devPortRows(context, levels, ports, onOpen, nested: true)),
);

/// 那一層的內容（說明、一個連接埠一列、「其他端口…」）。[nested]：推進去的一層（頂欄「⋯」裡），「其他端口」那一層照
/// `.menu.is-nested` 的寬；不是的（狀態列、交付卡從按鈕冒出的右鍵選單樣子）照右鍵選單的寬（至少 220）。
Widget devPortRows(
  BuildContext context,
  DropLevels levels,
  List<DevPort> ports,
  ValueChanged<int> onOpen, {
  bool nested = false,
}) {
  Widget manual(BuildContext context, DropLevels levels) =>
      ManualPort(onCancel: levels.pop, onOpen: (port) => levels.choose(() => onOpen(port)));
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (ports.isEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 2, 10, 6),
          child: Text(
            '本会话尚无运行中的开发服务器。CLI 启动开发服务器（例如 npm run dev）后，端口将显示在此处与输入卡下方。',
            style: TapText.sans(11.1429, height: 16.7143, color: TapTheme.colorsOf(context).mutedFg),
          ),
        ),
      for (final item in ports)
        LevelRow(
          icon: TapIcon.appWindow,
          label: ':${item.port}',
          hint: item.command.isNotEmpty ? item.command : '程序',
          onTap: () => levels.choose(() => onOpen(item.port)),
        ),
      LevelRow(
        icon: TapIcon.hash,
        label: '其他端口…',
        separated: ports.isNotEmpty,
        chevron: true,
        onTap: () => levels.push(
          DropLevel(
            title: '其他端口',
            builder: (context, levels) => nested
                ? SizedBox(width: _nestedWidth(context), child: manual(context, levels))
                : SizedBox(width: _contextWidth(context), child: manual(context, levels)),
          ),
        ),
      ),
    ],
  );
}

/// 右鍵選單樣子的那一層裡「其他端口」的內容寬：選單至少 220、最寬 320（扣掉框 1 與內距 4，左右各一）；輸入框與說明撐滿
/// 選單（網頁端那一層照內容最寬的說明排到 320）。
double _contextWidth(BuildContext context) {
  final touch = UiScale.touchOf(context);
  final px = cssPx(context);
  return math.min((touch ? 256.0 : 288.0) * px, MediaQuery.sizeOf(context).width - 16 * px) - 9 * px;
}

/// 電腦版狀態列的開發伺服器（`.status-dev`）：品牌色的 `:5173`（好幾個時後面寫「+N」），點了打開預覽，好幾個時先在它
/// 上面（或下面）冒出「预览开发服务器」那一層；預覽收起來時換成「返回预览」（淡品牌底），點了回到預覽。手機收在「更多」裡。
class DevPortChip extends StatefulWidget {
  const DevPortChip({super.key, required this.ports, required this.onOpen, this.hidden, this.onReturn});

  final List<DevPort> ports;
  final ValueChanged<int> onOpen;

  /// 預覽收起來了：那個連接埠（寫「返回预览」）。
  final int? hidden;
  final VoidCallback? onReturn;

  @override
  State<DevPortChip> createState() => _DevPortChipState();
}

class _DevPortChipState extends State<DevPortChip> {
  var _hover = false;
  var _down = false;

  Widget _chip(
    BuildContext context, {
    required String label,
    required String text,
    required bool open,
    VoidCallback? onTap,
  }) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    // 淡品牌底：按著、開著（返回预览、選單開著），滑鼠移上去（只給滑鼠）。
    final lit = open || _down || (_hover && !UiScale.touchOf(context));
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusPill,
      unit: px,
      child: Semantics(
        button: true,
        container: true,
        label: label,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _down = true),
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: onTap,
            child: Container(
              // 高 26u（跟狀態列的其他鈕一樣），左右 7，圖示 13 與字隔 4；字 12u、品牌色。
              height: 24.1429,
              padding: EdgeInsets.symmetric(horizontal: 7 * px),
              decoration: BoxDecoration(
                color: lit ? c.brandSoft : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4 * px,
                children: [
                  TapIconView(TapIcon.appWindow, size: 13 * px, color: c.brand),
                  // 數字等寬（`font-variant-numeric: tabular-nums`）。
                  Text(
                    text,
                    style: TapText.sans(
                      11.1429,
                      height: 16.7143,
                      color: c.brand,
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hidden = widget.hidden;
    if (hidden != null) {
      return _chip(context, label: '返回预览，端口 $hidden', text: '返回预览', open: true, onTap: widget.onReturn);
    }
    final ports = widget.ports;
    if (ports.isEmpty) return const SizedBox.shrink();
    final label = '预览开发服务器，端口 ${ports.map((item) => item.port).join('、')}';
    final text = ':${ports.first.port}${ports.length > 1 ? ' +${ports.length - 1}' : ''}';
    if (ports.length == 1) {
      return _chip(context, label: label, text: text, open: false, onTap: () => widget.onOpen(ports.first.port));
    }
    // 好幾個：在按鈕左緣往下 4 冒出右鍵選單樣子的那一層（放不下時往上翻），一打開就在「预览开发服务器」（沒有返回）。
    return DropMenu(
      contextMenu: true,
      dropdown: true,
      back: '预览开发服务器',
      place: (anchor) {
        final px = cssPx(context);
        return (x: anchor.left, y: anchor.bottom + 4 * px, flipY: anchor.top - 4 * px);
      },
      builder: (context, levels) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const LevelHead(back: '', title: '预览开发服务器', onBack: null),
          devPortRows(context, levels, ports, widget.onOpen),
        ],
      ),
      anchor: (open, toggle) => _chip(context, label: label, text: text, open: open, onTap: toggle),
    );
  }
}

/// 下一層裡的一項（網頁端 ContextMenu 的 MenuRow：`.menu > .level-body > [role='menuitem']`）：圖示 15、名稱撐滿，右邊
/// 等寬的小字（`small`，跟名稱隔 12）或往右的箭頭（14，淡一點）；觸控時 44 高、圓角 6。`separated`：上面隔 9、中間一條
/// 接縫（左右各留 8）。
class LevelRow extends StatefulWidget {
  const LevelRow({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.hint,
    this.chevron = false,
    this.separated = false,
  });

  final TapIcon icon;
  final String label;
  final VoidCallback onTap;
  final String? hint;
  final bool chevron;
  final bool separated;

  @override
  State<LevelRow> createState() => _LevelRowState();
}

class _LevelRowState extends State<LevelRow> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final hint = widget.hint;
    // 可以用鍵盤移到（Tab；Enter 也算點），移到時畫焦點的外框（`.menu` 裡的項目照全域的 `:focus-visible`）。
    final row = MenuItemFocus(
      onTap: widget.onTap,
      builder: (focused) => FocusRing(
        on: focused,
        radius: TapSizes.radiusXs * 6 / 5,
        child: Semantics(
          button: true,
          label: widget.label,
          hint: hint,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _over = true),
            onExit: (_) => setState(() => _over = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (_) => setState(() => _down = true),
              onTapCancel: () => setState(() => _down = false),
              onTapUp: (_) => setState(() => _down = false),
              onTap: widget.onTap,
              child: Container(
                constraints: BoxConstraints(minHeight: touch ? 34 : 30 * desktopPx),
                padding: const EdgeInsets.symmetric(horizontal: 9),
                decoration: BoxDecoration(
                  // 按下的那一下有底色（--fg 的 9%）；滑過的底色（--muted）只給滑鼠。
                  color: _down
                      ? c.fg.withValues(alpha: 0.09)
                      : !touch && _over
                      ? c.muted
                      : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.82),
                ),
                child: Row(
                  spacing: 8,
                  children: [
                    TapIconView(widget.icon, size: 14, color: c.mutedFg),
                    Expanded(
                      child: Text(
                        widget.label,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.8, height: 17.2, color: c.fg),
                      ),
                    ),
                    if (hint != null)
                      Padding(
                        padding: const EdgeInsets.only(left: 2),
                        child: Text(hint, style: TapText.mono(10.4, color: c.mutedFg)),
                      ),
                    if (widget.chevron)
                      Opacity(opacity: 0.7, child: TapIconView(TapIcon.chevronRight, size: 13.5, color: c.mutedFg)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (!widget.separated) return row;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Padding(padding: const EdgeInsets.only(top: 7), child: row),
        Positioned(left: 7, right: 7, top: 3, child: Container(height: 1, color: c.border.withValues(alpha: 0.78))),
      ],
    );
  }
}

/// 自己輸入本機的連接埠（`ManualPort`）：前面固定寫著 127.0.0.1:，只填數字；底下說明 Tap-Code 代為訪問，右下「取消」
/// 「打开」（1024 以上才按得下）。
class ManualPort extends StatefulWidget {
  const ManualPort({super.key, required this.onOpen, required this.onCancel});

  final ValueChanged<int> onOpen;
  final VoidCallback onCancel;

  @override
  State<ManualPort> createState() => _ManualPortState();
}

class _ManualPortState extends State<ManualPort> {
  final _text = TextEditingController();
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _text.addListener(() => setState(() {}));
    _focus.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit() {
    final port = manualPort(_text.text);
    if (port != null) widget.onOpen(port);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    final focused = _focus.hasFocus;
    final valid = manualPort(_text.text) != null;
    final small = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 4, 6, 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 4,
            children: [
              ExcludeSemantics(child: Text('本机端口（1024 以上）', style: small)),
              Semantics(
                label: '本机端口（1024 以上）',
                textField: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _focus.requestFocus,
                  child: AnimatedContainer(
                    duration: TapMotion.fast,
                    height: 34 * px,
                    padding: const EdgeInsets.only(left: 10),
                    decoration: BoxDecoration(
                      color: c.bg,
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8),
                      border: Border.all(color: focused ? c.ring : c.border),
                      boxShadow: [if (focused) BoxShadow(color: c.brandSoft, spreadRadius: 3)],
                    ),
                    child: Row(
                      children: [
                        ExcludeSemantics(
                          child: Text('127.0.0.1:', style: TapText.mono(15, height: 22.5, color: c.mutedFg)),
                        ),
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(1, 0, 10, 0),
                            child: CupertinoTextField(
                              cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                              controller: _text,
                              focusNode: _focus,
                              decoration: null,
                              padding: EdgeInsets.zero,
                              style: TapText.mono(16, color: c.fg),
                              placeholder: '5173',
                              placeholderStyle: TapText.mono(16, color: c.mutedFg),
                              cursorColor: c.brand,
                              keyboardType: TextInputType.number,
                              textInputAction: TextInputAction.go,
                              autocorrect: false,
                              enableSuggestions: false,
                              inputFormatters: [
                                TextInputFormatter.withFunction((old, value) {
                                  final digits = portDigits(value.text);
                                  if (digits == value.text) return value;
                                  return TextEditingValue(
                                    text: digits,
                                    selection: TextSelection.collapsed(offset: digits.length),
                                  );
                                }),
                              ],
                              onSubmitted: (_) => _submit(),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          Text(
            'Tap-Code 代为访问本机的端口，页面仅在此处显示，无法在其他标签页中打开，也无法读取 Tap-Code 的登录状态。',
            style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8,
            children: [
              TapButton(label: '取消', small: true, onPressed: widget.onCancel),
              TapButton(label: '打开', small: true, primary: true, onPressed: valid ? _submit : null),
            ],
          ),
        ],
      ),
    );
  }
}
