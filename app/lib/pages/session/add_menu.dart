// 輸入卡左下角的「+」（參考 codeg）：派給新會話、上傳圖片或檔案（放上路徑讓 CLI 去讀）、全部斜杠命令（同一個
// 選單裡的下一層，可搜尋）、直接鍵入，以及這個 CLI 的常用命令。往上展開，選完就關。對應 web/src/AddMenu.tsx 與
// web/src/CommandSheet.tsx 的 CommandList（styles.css 的 .menu.is-up、.add-menu.is-commands、.command-search、
// .command-groups）。
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart' show KeyDownEvent, KeyEvent, KeyUpEvent, LogicalKeyboardKey;

import '../../logic/agent_kinds.dart';
import '../../logic/composer.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/drop_menu.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/ui_scale.dart';
import '../../platform/text_input.dart';
import 'composer.dart' show ToolButton;

class AddMenu extends StatelessWidget {
  const AddMenu({
    super.key,
    required this.agent,
    required this.commands,
    required this.disabled,
    required this.uploading,
    required this.onUpload,
    required this.onDirect,
    required this.onCommand,
    this.onDispatch,
    this.onCamera,
    this.onAside,
    this.onHistory,
    this.onFullscreenEdit,
    this.onCommandSheet,
    this.onSecretEnv,
  });

  final String agent;
  final List<SlashCommand> commands;
  final bool disabled;

  /// 上傳中：「+」轉圈。
  final bool uploading;

  /// 上傳：`images` 是只選圖片（iOS 的相簿），否則不限類型。
  final ValueChanged<bool> onUpload;
  final VoidCallback onDirect;
  final ValueChanged<SlashCommand> onCommand;

  /// 派工：把草稿交給一個新的會話做；終端沒有。
  final VoidCallback? onDispatch;

  /// 拍照上傳（觸控端快捷入口）；未提供時沿用選圖入口。
  final VoidCallback? onCamera;

  /// 順便問（唯讀快問）。
  final VoidCallback? onAside;

  /// 打開 50 條歷史提示選擇單（移動網頁與單手補齊入口）。
  final VoidCallback? onHistory;

  /// 打開全屏草稿編輯面板。
  final VoidCallback? onFullscreenEdit;

  /// 直接打開全屏斜杠命令面板（未提供時於選單內推進命令清單層）。
  final VoidCallback? onCommandSheet;

  /// 打開「私密写入 .env」卡片（僅在新版執行內核宣告 `capabilities.secretEnv` 時提供）。
  final VoidCallback? onSecretEnv;

  @override
  Widget build(BuildContext context) {
    final quick = quickCommands(agent, commands);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return DropMenu(
      up: true,
      anchor: (open, toggle) => uploading
          ? SizedBox(
              width: 31.6,
              height: 31.6,
              child: Center(child: Spinner(size: 16, color: TapTheme.colorsOf(context).mutedFg)),
            )
          : ToolButton(icon: TapIcon.plus, label: '更多输入方式', onTap: disabled ? null : toggle),
      builder: (context, levels) {
        final topTiles = <_QuickTileData>[
          if (onCamera != null)
            _QuickTileData(icon: TapIcon.camera, title: '拍照', label: '拍照上传', onTap: () => levels.choose(onCamera!)),
          _QuickTileData(
            icon: TapIcon.imagePlus,
            title: '选图',
            label: '上传图片',
            onTap: () => levels.choose(() => onUpload(true)),
          ),
          _QuickTileData(
            icon: TapIcon.paperclip,
            title: '文件',
            label: '上传文件',
            onTap: () => levels.choose(() => onUpload(false)),
          ),
          if (onAside != null)
            _QuickTileData(
              icon: TapIcon.messageCircleQuestion,
              title: '顺便问',
              label: '顺便问',
              onTap: () => levels.choose(onAside!),
            ),
          if (onHistory != null)
            _QuickTileData(icon: TapIcon.history, title: '历史', label: '历史提示', onTap: () => levels.choose(onHistory!)),
          if (hasTranscript(agent))
            _QuickTileData(
              icon: TapIcon.slash,
              title: '命令',
              label: '斜杠命令',
              onTap: onCommandSheet != null
                  ? () => levels.choose(onCommandSheet!)
                  : () => levels.push(
                      DropLevel(
                        title: '斜杠命令',
                        wide: true,
                        form: true,
                        builder: (context, levels) =>
                            CommandList(commands: commands, onPick: (item) => levels.choose(() => onCommand(item))),
                      ),
                    ),
            ),
        ];
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (topTiles.isNotEmpty) ...[
              Padding(
                padding: EdgeInsets.fromLTRB(4 * px, 4 * px, 4 * px, 6 * px),
                child: _QuickTileGrid(tiles: topTiles, px: px),
              ),
              Container(
                height: px,
                margin: EdgeInsets.symmetric(horizontal: 6 * px, vertical: 2 * px),
                color: TapTheme.colorsOf(context).border.withValues(alpha: 0.65),
              ),
            ],
            if (onFullscreenEdit != null)
              DropItem(icon: TapIcon.maximize2, label: '全屏编辑', onTap: () => levels.choose(onFullscreenEdit!)),
            if (onDispatch != null)
              DropItem(
                icon: TapIcon.forward,
                label: '派给新会话…',
                hint: '交给一个新的会话去做，你留在这里',
                onTap: () => levels.choose(onDispatch!),
              ),
            if (onSecretEnv != null)
              DropItem(icon: TapIcon.keyRound, label: '私密写入 .env', onTap: () => levels.choose(onSecretEnv!)),
            DropItem(icon: TapIcon.keyboard, label: '直接键入', onTap: () => levels.choose(onDirect)),
            if (quick.isNotEmpty) ...[
              const DropLabel('常用命令'),
              for (final entry in quick)
                DropItem(
                  icon: entry.icon,
                  label: entry.label,
                  end: entry.item.command,
                  hint: entry.item.hint,
                  onTap: () => levels.choose(() => onCommand(entry.item)),
                ),
            ],
          ],
        );
      },
    );
  }
}

class _QuickTileData {
  const _QuickTileData({required this.icon, required this.title, required this.label, required this.onTap});

  final TapIcon icon;
  final String title;
  final String label;
  final VoidCallback onTap;
}

class _QuickTileGrid extends StatelessWidget {
  const _QuickTileGrid({required this.tiles, required this.px});

  final List<_QuickTileData> tiles;
  final double px;

  @override
  Widget build(BuildContext context) {
    final rows = <List<_QuickTileData>>[
      for (var i = 0; i < tiles.length; i += 3) tiles.sublist(i, i + 3 > tiles.length ? tiles.length : i + 3),
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      spacing: 6 * px,
      children: [
        for (final row in rows)
          Row(
            spacing: 6 * px,
            children: [
              for (var i = 0; i < 3; i++)
                Expanded(
                  child: i < row.length ? _QuickTile(data: row[i], px: px) : const SizedBox.shrink(),
                ),
            ],
          ),
      ],
    );
  }
}

class _QuickTile extends StatefulWidget {
  const _QuickTile({required this.data, required this.px});

  final _QuickTileData data;
  final double px;

  @override
  State<_QuickTile> createState() => _QuickTileState();
}

class _QuickTileState extends State<_QuickTile> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final lit = _down || (!touch && _over);
    final px = widget.px;
    return FocusTap(
      onTap: widget.data.onTap,
      radius: TapSizes.radiusSm * px,
      unit: px,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        label: widget.data.label,
        excludeSemantics: true,
        onTap: widget.data.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _down = true),
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.data.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 50 : 44 * px),
              padding: EdgeInsets.symmetric(horizontal: 6 * px, vertical: 7 * px),
              decoration: BoxDecoration(
                color: lit ? c.buttonHoverBg : c.muted,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 4 * px,
                children: [
                  TapIconView(widget.data.icon, size: 17 * px, color: lit ? c.fg : c.fg2),
                  Text(
                    widget.data.title,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.1429, height: 14.5, weight: FontWeight.w500, color: lit ? c.fg : c.fg2),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 搜尋與分組的命令清單（`CommandList`）：點選只把命令放進輸入卡，由你決定要不要補參數再送出（會打開 CLI 畫面、
/// 只印出結果的直接送出，見 SessionScreen 的 pickCommand）。
class CommandList extends StatefulWidget {
  const CommandList({super.key, required this.commands, required this.onPick, this.sheet = false});

  final List<SlashCommand> commands;
  final ValueChanged<SlashCommand> onPick;

  /// 放在「斜杠命令」面板裡（command_sheet.dart）：搜尋框 38 高、底下留 8，沒有符合的命令時那句置中；「+」選單裡的那一層
  /// 搜尋框 34 高、左右留 2、底下 6（`.add-menu.is-commands .command-search`）。
  final bool sheet;

  @override
  State<CommandList> createState() => _CommandListState();
}

class _CommandListState extends State<CommandList> {
  final _query = TextEditingController();
  final _focus = FocusNode(debugLabel: 'command-search');
  final _rowKeys = <String, GlobalKey>{};
  var _selected = 0;

  @override
  void dispose() {
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  GlobalKey _keyFor(String command) => _rowKeys.putIfAbsent(command, GlobalKey.new);

  void _ensureVisible(String command, {required bool forward}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _rowKeys[command]?.currentContext;
      if (ctx == null || Scrollable.maybeOf(ctx) == null) return;
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        alignmentPolicy: forward
            ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
            : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    });
  }

  KeyEventResult _onSearchKey(FocusNode node, KeyEvent event, List<SlashCommand> flat) {
    final composing = _query.value.composing;
    if (event is KeyUpEvent || (composing.isValid && !composing.isCollapsed)) return KeyEventResult.ignored;
    if (flat.isEmpty) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
      final forward = key == LogicalKeyboardKey.arrowDown;
      final next = (_selected + (forward ? 1 : -1) + flat.length) % flat.length;
      setState(() => _selected = next);
      _ensureVisible(flat[next].command, forward: forward);
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent && (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter)) {
      widget.onPick(flat[_selected.clamp(0, flat.length - 1)]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final groups = commandGroups(widget.commands, _query.text);
    final flat = [for (final group in groups) ...group.items];
    final selectedIndex = flat.isEmpty ? -1 : _selected.clamp(0, flat.length - 1);
    final selectedCommand = selectedIndex >= 0 ? flat[selectedIndex].command : null;
    final field = TapText.sans(13, height: 18, color: c.fg);
    // 搜尋框的外距、內距、間距、圓角與圖示，分組標題的內距與間距是 CSS 像素：滑鼠操作時乘 desktopPx（高度跟著介面大小，
    // 照觸控的數寫）。
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // `.command-search`：淡底的搜尋框（34 高），電腦上一打開就能打字（觸控時不自己叫出鍵盤）。
        Container(
          height: (widget.sheet ? 38 : 34) * 13 / 14,
          margin: widget.sheet ? EdgeInsets.only(bottom: 8 * px) : EdgeInsets.fromLTRB(2 * px, 0, 2 * px, 6 * px),
          padding: EdgeInsets.symmetric(horizontal: 12 * px),
          decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * px)),
          child: Row(
            spacing: 8 * px,
            children: [
              TapIconView(TapIcon.search, size: 15 * px, color: c.mutedFg),
              Expanded(
                // 合併成一個輸入框的節點（名稱「搜索命令」，提示是佔位字），不多出一層。
                child: MergeSemantics(
                  child: Semantics(
                    label: '搜索命令',
                    child: Focus(
                      canRequestFocus: false,
                      skipTraversal: true,
                      onKeyEvent: (node, event) => _onSearchKey(node, event, flat),
                      child: CupertinoTextField(
                        cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                        controller: _query,
                        focusNode: _focus,
                        autofocus: !touch,
                        decoration: null,
                        padding: EdgeInsets.zero,
                        style: field,
                        placeholder: '搜索命令或说明',
                        placeholderStyle: field.copyWith(color: c.mutedFg),
                        cursorColor: c.brand,
                        autocorrect: false,
                        enableSuggestions: platformEnableSuggestions(),
                        textCapitalization: TextCapitalization.none,
                        onChanged: (_) => setState(() => _selected = 0),
                      ),
                    ),
                  ),
                ),
              ),
              if (_query.text.isNotEmpty)
                TouchHitPad(
                  enabled: touch,
                  minWidth: 36,
                  minHeight: 36,
                  child: FocusTap(
                    onTap: () {
                      _query.clear();
                      setState(() => _selected = 0);
                      _focus.requestFocus();
                    },
                    radius: TapSizes.radiusSm * px,
                    unit: px,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: '清除搜索',
                      excludeSemantics: true,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () {
                          _query.clear();
                          setState(() => _selected = 0);
                          _focus.requestFocus();
                        },
                        child: Padding(
                          padding: EdgeInsets.all(2 * px),
                          child: TapIconView(TapIcon.x, size: 14 * px, color: c.mutedFg),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            padding: EdgeInsets.only(bottom: 4 * px),
            children: [
              for (final (index, group) in groups.indexed) ...[
                if (index > 0) SizedBox(height: 10 * px),
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8 * px, vertical: 4 * px),
                  child: Text(
                    group.label,
                    style: TapText.sans(10.6786, height: 16, weight: FontWeight.w500, color: c.mutedFg),
                  ),
                ),
                for (final item in group.items)
                  _Row(
                    key: _keyFor(item.command),
                    item: item,
                    selected: !touch && item.command == selectedCommand,
                    onTap: () => widget.onPick(item),
                  ),
              ],
              if (groups.isEmpty)
                Padding(
                  padding: widget.sheet
                      ? EdgeInsets.all(16 * px)
                      : EdgeInsets.symmetric(horizontal: 8 * px, vertical: 12 * px),
                  child: Text(
                    '没有匹配的命令',
                    textAlign: widget.sheet ? TextAlign.center : null,
                    style: TapText.sans(11.6071, height: 17.4, color: c.mutedFg),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 一條命令（`.command-groups button`）：命令（品牌色、等寬）與參數提示、說明（放不下的截掉）、右邊「终端」標記。
class _Row extends StatefulWidget {
  const _Row({super.key, required this.item, this.selected = false, required this.onTap});

  final SlashCommand item;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final item = widget.item;
    final tag = terminalTagTitle(item);
    final touch = UiScale.touchOf(context);
    // 內距 6 8、間距 10、圓角與「终端」標記的內距是 CSS 像素：滑鼠操作時乘 desktopPx。
    final px = touch ? 1.0 : desktopPx;
    final selectedBg = mix(c.brand, theme.dark ? 0.18 : 0.10, c.panelBg, space: MixSpace.oklab);
    return Semantics(
      button: true,
      selected: widget.selected ? true : null,
      label: [item.command, item.argumentHint, item.hint].where((part) => (part ?? '').isNotEmpty).join(' '),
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
            constraints: BoxConstraints(minHeight: touch ? 36 * 13 / 14 : 34 * 13 / 14),
            padding: EdgeInsets.symmetric(horizontal: 8 * px, vertical: 6 * px),
            decoration: BoxDecoration(
              color: _down
                  ? c.fg.withValues(alpha: 0.09)
                  : widget.selected
                  ? selectedBg
                  : (!touch && _over ? c.muted : null),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
            ),
            // 字照 CSS 的 half-leading 排（多出來的行高上下各一半）；照比例分配時等寬的命令往下掉約 2。
            child: DefaultTextStyle.merge(
              style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
              // `display: grid; align-items: baseline`：命令、參數、說明與「终端」對齊同一條基線，整組貼著上面的內距；
              // 若採上下置中，加上行高分配會讓文字基線偏低。
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                spacing: 10 * px,
                children: [
                  Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: item.command,
                          style: TapText.mono(12.0714, height: 18, color: c.brand),
                        ),
                        if ((item.argumentHint ?? '').isNotEmpty)
                          TextSpan(
                            text: ' ${item.argumentHint}',
                            style: TapText.mono(10.6786, height: 18, color: c.mutedFg),
                          ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Text(
                      item.hint,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.6071, height: 17.4, color: c.mutedFg),
                    ),
                  ),
                  if (tag != null)
                    Container(
                      padding: EdgeInsets.symmetric(horizontal: 6 * px),
                      decoration: BoxDecoration(
                        color: c.muted,
                        borderRadius: BorderRadius.circular(TapSizes.radiusXs * px),
                      ),
                      child: Text('终端', style: TapText.sans(10.2143, height: 16, color: c.mutedFg)),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
