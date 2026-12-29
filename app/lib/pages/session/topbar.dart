// 會話畫面的頂部列（手機版）。對應 web/src/SessionView.tsx 的 `header.topbar`（2650 行起）、TopbarNav.tsx 的
// WaitingBadge 與 styles.css 的 .topbar、.topbar-title、.view-toggle、.icon-button、sidebarNav.css 的 .badge.is-count。
// 數字照網頁端量的（402 寬的手機）：高 44、底線 1、左右留 2；三欄（選單鈕、標題、右邊一組按鈕）之間隔 2，標題左邊
// 再留 2；按鈕 31.6 見方、圓角 8、圖示 18。標題左右滑換會話見 swipe_title.dart。
// 電腦上有標籤時（`tabs`）這一列換成標籤列那一行（tabbar.css）：標籤在左，頂欄只剩按鈕併在右邊（滑鼠的按鈕 32 見方）。
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/events.dart';
import '../../logic/update.dart' show NoticeNone;
import '../../platform/platform.dart' show isWebApp;
import '../../platform/window_chrome.dart';
import '../../state/client_update.dart';
import '../../state/direct_client_updater.dart';
import '../../state/self_update.dart';
import '../../state/notice_feeds.dart' show UpdateFeed, nativeClientPlatform;
import '../../state/web_update_feed.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TouchHitPad;
import '../../ui/glyph.dart';
import '../../ui/icon.dart';
import '../../ui/notch_frame.dart' show NotchScope, NotchTone;
import '../../ui/key_focus.dart';
import '../../ui/pixel_seam.dart';
import '../../ui/theme_part.dart';
import '../../ui/ui_scale.dart';
import '../session_tabs.dart' show TabRow;
import '../tab_overview.dart' show MobileTabCountButton, TopbarPullOpenDetector;
import 'swipe_title.dart';

/// 對話或終端。
enum StageView { chat, terminal }

class Topbar extends StatelessWidget {
  const Topbar({
    super.key,
    required this.title,
    required this.state,
    required this.link,
    this.linkLabel,
    required this.subtitle,
    required this.waiting,
    required this.onMenu,
    this.onMenuLongPress,
    required this.onInspector,
    required this.onMore,
    this.more,
    this.view,
    this.onView,
    this.swipe,
    this.onTapTitle,
    this.inspectorOpen,
    this.dockOpen,
    this.onDock,
    this.tabs,
    this.updates,
    this.onNew,
  });

  final String title;
  final GlyphState state;

  /// 標題下面那一行開頭的連線點：照這個會話的串流（網頁端 SessionView.tsx 的 `.link-dot`：連上是綠點，沒連上、被斷開都是
  /// 一閃一閃的紅點），不照工作區的事件連線。
  final Link link;

  /// 連線點的無障礙名稱（網頁端的 aria-label：「已连接」「已断开」「重新连接中」）；沒給時照 [link] 寫。
  final String? linkLabel;

  /// 第二行：「專案 · CLI」（等寬字）。
  final String subtitle;

  /// 除了正在看的這個，還有幾個會話在等你（選單鈕上的角標）。
  final int waiting;

  /// 打開會話欄；電腦版的會話欄固定在左邊，沒有這顆（null）。
  final VoidCallback? onMenu;

  /// 長按選單鈕（帶待處理角標時觸發輕震並直跳下一個待處理會話）。
  final VoidCallback? onMenuLongPress;
  final VoidCallback onInspector;
  final VoidCallback onMore;

  /// 換掉右上角的「⋯」（會彈出「更多操作」選單的那一顆，見 more_menu.dart）。
  final Widget? more;

  /// 對話／終端的切換：有對話紀錄的 CLI 才有；終端會話是 null。
  final StageView? view;
  final ValueChanged<StageView>? onView;

  /// 手機上左右滑標題換到會話欄裡相鄰的會話（工作區給）；電腦版沒有。
  final TitleSwipe? swipe;

  /// 輕點標題（查看完整標題與一鍵重命名）。
  final VoidCallback? onTapTitle;

  /// 電腦上右側欄開著沒有（那顆按鈕是收起、展開：web/src/App.tsx 的 .inspector-toggle）；手機是 null（打開那一頁）。
  final bool? inspectorOpen;

  /// 電腦上終端放在對話下面時（設定的「开的终端」）：那個面板開著沒有；null 時沒有這顆鍵。
  final bool? dockOpen;
  final VoidCallback? onDock;

  /// 電腦上的標籤列（pages/session_tabs.dart）：有給時這一列就是標籤列那一行，頂欄只剩按鈕、併在標籤右邊。
  final Widget? tabs;

  /// 本機的更新摘要：手機上選單鈕沒有角標時，有新版可以更新就畫一個小點（見 [MenuButton]）；電腦版不給。
  final UpdateFeed? updates;

  /// 手機上「新建会话」（同一個專案、同一個 CLI）：沒有對話／終端切換鍵時（終端會話、加進來的 CLI）放在切換鍵的位置
  /// （網頁端 SessionView.tsx 的 `viewToggle || (mobile && 新建会话)`），有切換鍵時在「⋯」裡。電腦版不給（在會話欄與
  /// 標籤列）。
  final VoidCallback? onNew;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    if (tabs case final tabs?) return _deskBar(context, c, tabs);
    // 主題的掛勾樣式（`[data-part="topbar"]`）：底與框（例如底線換粗、換色）。
    return ThemePart(part: 'topbar', effects: false, builder: (context, part) => _bar(context, c, part));
  }

  Widget _bar(BuildContext context, TapColors c, PartStyle part) {
    final border = Border(bottom: BorderSide(color: c.border));
    final leftInset = MainTopBarInset.of(context);
    final leftPad = leftInset > 0 ? math.max(2.0, leftInset) : 2.0;
    final ignoreTitlePointer = WindowChrome.isMacOS && !UiScale.touchOf(context);
    // 底邊的接縫對齊實體像素畫（ui/pixel_seam.dart）；Container 照舊留 1 的位置。
    Widget bar(Decoration decoration) => Container(
      height: 44,
      decoration: decoration,
      child: WindowDragStack(
        child: Padding(
          padding: EdgeInsets.fromLTRB(leftPad, 0, 2, 0),
          child: Row(
            children: [
              if (onMenu case final onMenu?) ...[
                MenuButton(
                  icon: TapIcon.panelLeft,
                  waiting: waiting,
                  updates: updates,
                  onTap: onMenu,
                  onLongPress: onMenuLongPress,
                ),
                const SizedBox(width: 2),
              ] else
                const SizedBox(width: 10),
              Expanded(
                child: IgnorePointer(
                  ignoring: ignoreTitlePointer,
                  child: Semantics(
                    container: true,
                    child: SwipeTitle(
                      swipe: swipe,
                      onTap: onTapTitle,
                      child: TopbarTitleLines(
                        state: state,
                        title: title,
                        subtitle: subtitle,
                        link: link,
                        linkLabel: linkLabel,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 2),
              if (view != null)
                _ViewToggle(view: view!, onView: onView!)
              else if (onNew case final onNew?)
                // square-pen 17（`.topbar-actions` 的第一顆，31.6 見方）。
                TopbarButton(icon: TapIcon.squarePen, label: '新建会话', size: 17, onTap: onNew),
              // 終端放在對話下面時：打開、收起那個面板（開著時是按下的樣子）。
              if (dockOpen case final open?)
                TopbarButton(
                  icon: TapIcon.panelBottom,
                  label: '下面的终端',
                  size: 17,
                  pressed: open,
                  onTap: onDock ?? () {},
                ),
              switch (inspectorOpen) {
                null => TopbarButton(icon: TapIcon.panelRight, label: '打开右侧栏（详情、改动、文件、Git、终端）', onTap: onInspector),
                true => TopbarButton(icon: TapIcon.panelRightClose, label: '收起右侧栏', onTap: onInspector),
                false => TopbarButton(
                  icon: TapIcon.panelRightOpen,
                  label: '展开右侧栏（详情、改动、文件、Git、终端）',
                  onTap: onInspector,
                ),
              },
              if (onMenu != null) const MobileTabCountButton(),
              more ?? TopbarButton(icon: TapIcon.ellipsis, label: '更多操作', onTap: onMore),
            ],
          ),
        ),
      ),
    );
    final seamed = part.isEmpty
        ? PixelSeams(
            border: border,
            child: bar(BoxDecoration(border: PixelSeams.placeholder(border))),
          )
        : pixelSeamed(
            context,
            PartSurface(
              part,
              color: const Color(0x00000000),
              border: border,
              current: c.fg,
              scale: UiScale.touchOf(context) ? 1.0 : desktopPx,
            ),
            bar,
          );
    return TopbarPullOpenDetector(enabled: onMenu != null, child: seamed);
  }

  /// 電腦上有標籤時，頂欄併進標籤列那一行的右邊（tabbar.css 最下面那一段）：46 高、標籤列的底色與底線；標題與狀態寫在
  /// 標籤上，這裡只有按鈕（對話／終端、下面的终端、⋯），左邊一條短短的分隔線跟標籤分開；最右邊是右側欄的開關
  /// （網頁端 App 的 .inspector-toggle：離右緣 8，開著、收著都在這裡，開關右側欄時這一行不動）。
  Widget _deskBar(BuildContext context, TapColors c, Widget tabs) {
    const px = desktopPx;
    final open = inspectorOpen ?? false;
    return TabRow(
      tabs: tabs,
      trailing: [
        // 左邊一條短短的分隔線（`::before`，上下各留 13）：畫在左邊 10 的留白裡，不佔寬度。
        Container(
          width: 10 * px,
          alignment: Alignment.centerLeft,
          // 用外框時（ui/notch_frame.dart）這一行只有那一條輪廓線，不另外畫分隔線。
          child: NotchScope.of(context) != null ? null : Container(width: px, height: 20 * px, color: c.border),
        ),
        if (view != null) ...[_ViewToggle(view: view!, onView: onView!, desk: true), SizedBox(width: 2 * px)],
        if (dockOpen case final open?) ...[
          TopbarButton(icon: TapIcon.panelBottom, label: '下面的终端', size: 17, pressed: open, onTap: onDock ?? () {}),
          SizedBox(width: 2 * px),
        ],
        more ?? TopbarButton(icon: TapIcon.ellipsis, label: '更多操作', onTap: onMore),
        SizedBox(width: 8 * px),
        TopbarButton(
          icon: open ? TapIcon.panelRightClose : TapIcon.panelRightOpen,
          label: open ? '收起右侧栏' : '展开右侧栏（详情、改动、文件、Git、终端）',
          size: 16,
          onTap: onInspector,
        ),
        SizedBox(width: 8 * px),
      ],
    );
  }
}

/// 標題的兩行（`.topbar-title` 的 h1 與 p）：狀態點與標題（600）、連線點與「項目 · CLI」（等寬字）。滑動時從旁邊
/// 跟進來的相鄰標題（swipe_title.dart）也是這個樣子，只是沒有連線點。高度照字的兩行（網頁端在頂欄裡上下置中，
/// 按得到的範圍也只有這麼高）。
class TopbarTitleLines extends StatelessWidget {
  const TopbarTitleLines({
    super.key,
    required this.state,
    required this.title,
    required this.subtitle,
    this.link,
    this.linkLabel,
  });

  final GlyphState state;
  final String title;
  final String subtitle;

  /// 連線點；相鄰的標題沒有。
  final Link? link;

  /// 連線點的無障礙名稱；沒給時照 [link] 寫。
  final String? linkLabel;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 主題的掛勾樣式（`[data-part="topbar-title"]`，`.topbar-title h1`）：會話名稱的字體、字重、字距、字色、大小寫。
    final part = PartScope.resolve(context, [const PartNode('topbar-title')]);
    // 標題行保持純淨文字，將單一狀態圓點整合至副標行前（連線異常時優先顯示斷線／重連點），
    // 同時保留各自獨立的語意標籤節點，避免左上角與選單角標堆疊多顆彩點。
    final link = this.link;
    final offline = link != null && link != Link.online;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          PartText.text(part, title),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: PartText.style(part, TapText.sans(12.5357, height: 16.2964, weight: FontWeight.w600, color: c.fg)),
        ),
        Row(
          children: [
            SizedBox.square(
              dimension: 8,
              child: Stack(
                alignment: Alignment.center,
                clipBehavior: Clip.none,
                children: [
                  Semantics(
                    container: true,
                    label: _stateLabel(state),
                    child: offline ? const SizedBox.square(dimension: 7) : StateGlyph(state),
                  ),
                  if (link != null)
                    Semantics(
                      container: true,
                      label: linkLabel ?? _linkLabel(link),
                      child: offline ? LinkDot(link) : const SizedBox.square(dimension: 6),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.mono(9.75, height: 13.65, color: c.mutedFg),
              ),
            ),
          ],
        ),
      ],
    );
  }

  static String _stateLabel(GlyphState state) => switch (state) {
    GlyphState.attention => '等你处理',
    GlyphState.flowing => '输出中',
    GlyphState.running => '运行中',
    GlyphState.exited => '已结束',
    GlyphState.interrupted => '已中断',
  };

  static String _linkLabel(Link link) => switch (link) {
    Link.online => '已连接',
    Link.connecting => '正在连接',
    _ => '未连接',
  };
}

/// 頂部列的圖示按鈕（`.icon-button`）：31.6 見方、圓角 8；按著時 --muted 的底、--fg 的圖示（`.icon-button:active`，觸控
/// 也一樣），開關鍵按下時按著照舊是選中的樣子。
class TopbarButton extends StatefulWidget {
  const TopbarButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.onLongPress,
    this.size = 18,
    this.pressed,
  });

  final TapIcon icon;
  final String label;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final double size;

  /// 開關鍵（`aria-pressed`）：按下時是品牌色薄染的底、品牌色的圖示（`.topbar-dock[aria-pressed='true']`）。
  final bool? pressed;

  @override
  State<TopbarButton> createState() => _TopbarButtonState();
}

class _TopbarButtonState extends State<TopbarButton> {
  bool _down = false;
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final on = widget.pressed == true;
    // 電腦（滑鼠）：32 見方（--hit）、圖示照網頁端的 CSS 像素，滑過時 --muted 的底、--fg 的圖示（`.icon-button:hover`）。
    final fine = !UiScale.touchOf(context);
    final px = fine ? desktopPx : 1.0;
    final side = fine ? 32 * desktopPx : 31.6;
    final lit = _down || (fine && _hover);
    // 鍵盤焦點（ui/key_focus.dart）：`.icon-button` 的外框照圓角 8。
    return TouchHitPad(
      minWidth: 38,
      minHeight: 38,
      enabled: !fine,
      child: FocusTap(
        onTap: widget.onTap,
        radius: TapSizes.radiusSm * px,
        unit: px,
        onPress: (down) => setState(() => _down = down),
        child: Semantics(
          button: true,
          toggled: widget.pressed,
          label: widget.label,
          excludeSemantics: true,
          onLongPress: widget.onLongPress,
          child: MouseRegion(
            cursor: fine ? SystemMouseCursors.click : MouseCursor.defer,
            onEnter: fine ? (_) => setState(() => _hover = true) : null,
            onExit: fine ? (_) => setState(() => _hover = false) : null,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (_) => setState(() => _down = true),
              onTapCancel: () => setState(() => _down = false),
              onTapUp: (_) => setState(() => _down = false),
              onTap: widget.onTap,
              onLongPress: widget.onLongPress == null
                  ? null
                  : () {
                      setState(() => _down = false);
                      widget.onLongPress!();
                    },
              // 主題的掛勾樣式（`[data-part="icon-button"]`）：底、圓角、圖示的顏色。
              child: PartIconBox(
                width: side,
                height: side,
                radius: BorderRadius.circular(TapSizes.radiusSm * px),
                color: on ? c.brandSoft : (lit ? c.muted : null),
                // 按著（觸控也算）與滑鼠滑過一樣是 --fg 的圖示；以前觸控按著時圖示照舊是說明灰。
                ink: on ? c.brand : (lit ? c.fg : c.mutedFg),
                hover: fine && _hover,
                active: _down,
                scale: px,
                builder: (ink) => TapIconView(widget.icon, size: widget.size * px, color: ink),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 手機頂欄打開會話欄的那一顆（網頁端 SessionView.tsx、App.tsx 的 `.topbar-menu` 加 TopbarNav.tsx 的 WaitingBadge）：
/// 右上角是其他會話在等你的數量；沒有在等你、本機有新版可以更新時是一個品牌色的小點（`.badge.is-update`，點開抽屜在底部
/// 那一行更新）。名稱照網頁端寫在等你的數量或「可以更新 Tap-Code」。[updates] 有人聽時才定時讀（網頁端只在手機上問）。
/// 原生版的客户端有新版本時（[UpdateFeed.client]）也畫這個小點：點開抽屜，底部的設定鍵上同樣一個小點。
class MenuButton extends StatelessWidget {
  const MenuButton({
    super.key,
    required this.icon,
    required this.waiting,
    required this.onTap,
    this.onLongPress,
    this.updates,
    this.size = 18,
  });

  final TapIcon icon;
  final int waiting;
  final VoidCallback onTap;

  /// 長按選單鈕：帶待處理角標時觸發輕震並直跳下一個待處理會話。
  final VoidCallback? onLongPress;
  final UpdateFeed? updates;

  /// 圖示的大小（會話頂欄的 PanelLeft 18，首頁的 Menu 19）。
  final double size;

  @override
  Widget build(BuildContext context) {
    final feed = updates;
    final isNative = nativeClientPlatform() != null;
    if (feed == null && !isNative && !isWebApp) return _button(context, update: false);
    final updater = DirectClientUpdater.instance;
    final selfUpdate = isNative ? (SelfUpdateController.instance..ensureSynced()) : null;
    final webFeed = isWebApp && feed != null ? workspaceWebUpdateFeed(feed.api, backendId: feed.backendId) : null;
    final listenables = <Listenable>[
      ?feed,
      if (isNative) updater,
      ?selfUpdate,
      if (isNative && updater.prefs != null) updater.prefs!,
      if (isWebApp) ClientUpdate.instance,
      ?webFeed,
    ];
    if (listenables.isEmpty) return _button(context, update: false);
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) => _button(
        context,
        update: feed != null && feed.notice(clock.now().millisecondsSinceEpoch) is! NoticeNone,
        client: isNative
            ? (updater.noticeRelease() != null || (selfUpdate?.hasPendingInstall ?? false))
            : (isWebApp && (ClientUpdate.instance.ready || (webFeed?.hasUpdateNotice ?? false))),
      ),
    );
  }

  Widget _button(BuildContext context, {required bool update, bool client = false}) {
    final label = waiting > 0
        ? '查看会话（$waiting 个在等你）'
        : update
        ? '查看会话（可以更新执行内核）'
        : client
        ? '查看会话（客户端有新版本）'
        : '查看会话';
    final VoidCallback? jumpWaiting = waiting > 0 && onLongPress != null
        ? () {
            HapticFeedback.lightImpact();
            onLongPress!();
          }
        : null;
    return TouchHitPad(
      minWidth: 38,
      minHeight: 38,
      enabled: UiScale.touchOf(context),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          TopbarButton(icon: icon, size: size, label: label, onTap: onTap, onLongPress: jumpWaiting),
          if (waiting > 0)
            // 角標畫在按鈕裡（網頁端是按鈕的子元素）：點在角標上照樣是按這顆鈕。
            Positioned(top: 2, right: 1, child: IgnorePointer(child: CountBadge(waiting)))
          else if (update || client)
            const Positioned(top: 6, right: 6, child: UpdateDot()),
        ],
      ),
    );
  }
}

/// 選單鈕上「可以更新」的小點（`.badge.is-update`）：8 見方的品牌色圓點，外面一圈 2 的頁面底色。
class UpdateDot extends StatelessWidget {
  const UpdateDot({super.key, this.unit = 1, this.ring});

  /// CSS 像素乘多少（電腦版的會話欄是 desktopPx）。
  final double unit;

  /// 外面那一圈的顏色（後面的底色）；沒給是頁面的底色（電腦版的會話欄給 --sidebar-bg）。
  final Color? ring;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return IgnorePointer(
      child: Container(
        width: 8 * unit,
        height: 8 * unit,
        decoration: BoxDecoration(
          color: c.brand,
          shape: BoxShape.circle,
          boxShadow: [BoxShadow(color: ring ?? c.bg, spreadRadius: 2 * unit)],
        ),
      ),
    );
  }
}

/// 選單鈕上的數字（`.badge.is-count`）：提醒色的底、深色的字，外面一圈頁面的底色。
/// 「N 个在等你」的角標（網頁端的 WaitingBadge）。
class CountBadge extends StatelessWidget {
  const CountBadge(this.count, {super.key});

  final int count;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Container(
      constraints: const BoxConstraints(minWidth: 16),
      height: 16,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: c.warning,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm),
        boxShadow: [BoxShadow(color: c.bg, spreadRadius: 2)],
      ),
      child: Text(
        count > 99 ? '99+' : '$count',
        style: TapText.sans(
          10,
          height: 16,
          weight: FontWeight.w600,
          color: const Color(0xff231000),
        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
      ),
    );
  }
}

/// 對話／終端的切換（`.view-toggle`）：淡底、圓角 9、內距 2；選中的那格是頁面的底色加一點陰影。
class _ViewToggle extends StatelessWidget {
  const _ViewToggle({required this.view, required this.onView, this.desk = false});

  final StageView view;
  final ValueChanged<StageView> onView;

  /// 電腦上併進標籤列那一行：用外框時是帶字的切換條（[_ViewSwitch]）；沒有外框的主題只留圖示，一格 36×26（左右 10、圖示
  /// 16）、圓角 7，外框內距 2、圓角 9；滑過的字是 --fg。
  final bool desk;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = desk ? desktopPx : 1.0;
    Widget tab(StageView value, TapIcon icon, String label) => _ViewTab(
      on: value == view,
      icon: icon,
      label: label,
      width: desk ? 36 * px : 30,
      height: desk ? 26 * px : 28,
      px: px,
      hover: desk,
      onTap: () => onView(value),
    );

    final touch = UiScale.touchOf(context);
    // 用外框時（ui/notch_frame.dart）標籤是頁面突出的一塊，這裡用同樣的說法：一條淡底，選中的那一格是頁面的底色。
    if (desk) {
      if (NotchScope.of(context) case final tone?) return _ViewSwitch(view: view, onView: onView, tone: tone, px: px);
    }
    return TouchHitPad(
      minWidth: 38,
      minHeight: 38,
      enabled: touch,
      child: Semantics(
        label: '显示方式',
        container: true,
        child: Container(
          padding: EdgeInsets.all(2 * px),
          decoration: BoxDecoration(
            color: c.muted,
            border: Border.all(color: c.border, width: px),
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * px),
          ),
          child: Row(
            spacing: 2 * px,
            children: [
              tab(StageView.chat, TapIcon.messagesSquare, '对话'),
              tab(StageView.terminal, TapIcon.squareTerminal, '终端'),
            ],
          ),
        ),
      ),
    );
  }
}

/// 「对话｜终端」的切換條（電腦、用外框時）：淡底高 28、內距 2、圓角 9，沒有框線；選中的底塊高 24、圓角 7，換的時候滑到
/// 另一格。兩格一樣寬、都照粗體佔好寬度，切換時只有底塊在畫，整行不重新排版。
class _ViewSwitch extends StatelessWidget {
  const _ViewSwitch({required this.view, required this.onView, required this.tone, required this.px});

  final StageView view;
  final ValueChanged<StageView> onView;
  final NotchTone tone;
  final double px;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final track = Color.alphaBlend(c.fg.withValues(alpha: 0.07), tone.chrome);
    return Semantics(
      label: '显示方式',
      container: true,
      child: RepaintBoundary(
        child: Container(
          height: 28 * px,
          padding: EdgeInsets.all(2 * px),
          decoration: BoxDecoration(color: track, borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * px)),
          child: IntrinsicWidth(
            child: Stack(
              children: [
                Positioned.fill(
                  child: FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: 0.5,
                    heightFactor: 1,
                    child: AnimatedSlide(
                      offset: Offset(view == StageView.chat ? 0 : 1, 0),
                      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : TapMotion.fast,
                      curve: TapMotion.ease,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: _thumb(track),
                          borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * px),
                          boxShadow: [
                            // 深色的頁面比淡底暗，只靠底色不夠清楚：外面加一圈細邊（疊在淡底上才看得出來，畫在裡面會跟淡底
                            // 幾乎同色）。
                            if (theme.dark) BoxShadow(color: c.fg.withValues(alpha: 0.08), spreadRadius: px),
                            BoxShadow(
                              color: theme.dark ? const Color(0x4d000000) : c.fg.withValues(alpha: 0.1),
                              offset: Offset(0, px),
                              blurRadius: 2 * px,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Row(
                  children: [
                    for (final (value, label) in const [(StageView.chat, '对话'), (StageView.terminal, '终端')])
                      Expanded(
                        child: _ViewWord(on: value == view, label: label, px: px, onTap: () => onView(value)),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 選中那一格的底色：頁面的底色，跟目前的標籤是同一塊。頁面跟會話欄的深淺反過來的主題，頁面可能剛好跟淡底差不多：改用
  /// 標籤列的底色，它跟淡底一定差著那 7%。
  Color _thumb(Color track) {
    double level(Color color) => (color.r + color.g + color.b) / 3;
    return (level(tone.page) - level(track)).abs() < 0.05 ? tone.chrome : tone.page;
  }
}

class _ViewWord extends StatefulWidget {
  const _ViewWord({required this.on, required this.label, required this.px, required this.onTap});

  final bool on;
  final String label;
  final double px;
  final VoidCallback onTap;

  @override
  State<_ViewWord> createState() => _ViewWordState();
}

class _ViewWordState extends State<_ViewWord> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = widget.px;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * 7 / 8 * px,
      unit: px,
      child: Semantics(
        button: true,
        selected: widget.on,
        label: widget.label,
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
              height: 24 * px,
              padding: EdgeInsets.symmetric(horizontal: 10 * px),
              alignment: Alignment.center,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  // 粗的字寬一點：先照粗的佔好寬度，切換時旁邊的不動。
                  Opacity(opacity: 0, child: Text(widget.label, style: _style(c, on: true))),
                  Text(widget.label, style: _style(c, on: widget.on)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  TextStyle _style(TapColors c, {required bool on}) => TapText.sans(
    12.0714,
    height: 16,
    weight: on ? FontWeight.w600 : FontWeight.w400,
    color: on || _hover ? c.fg : c.mutedFg,
  );
}

/// 對話／終端的一格：選中的是頁面的底色加一點陰影（0 1px 2px），沒選中的圖示是 --muted-fg（滑鼠滑過換成 --fg）。
class _ViewTab extends StatefulWidget {
  const _ViewTab({
    required this.on,
    required this.icon,
    required this.label,
    required this.width,
    required this.height,
    required this.px,
    required this.hover,
    required this.onTap,
  });

  final bool on;
  final TapIcon icon;
  final String label;
  final double width;
  final double height;
  final double px;
  final bool hover;
  final VoidCallback onTap;

  @override
  State<_ViewTab> createState() => _ViewTabState();
}

class _ViewTabState extends State<_ViewTab> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final px = widget.px;
    final on = widget.on;
    // 兩格都在 Tab 的順序裡（網頁端兩顆都是 button）。
    return TouchHitPad(
      minWidth: 38,
      minHeight: 38,
      enabled: UiScale.touchOf(context),
      child: FocusTap(
        onTap: widget.onTap,
        radius: TapSizes.radiusSm * 7 / 8 * px,
        unit: px,
        child: Semantics(
          button: true,
          selected: on,
          label: widget.label,
          excludeSemantics: true,
          child: MouseRegion(
            onEnter: widget.hover ? (_) => setState(() => _hover = true) : null,
            onExit: widget.hover ? (_) => setState(() => _hover = false) : null,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: Container(
                width: widget.width,
                height: widget.height,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: on ? (theme.dark ? c.borderStrong : c.panelBg) : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * px),
                  boxShadow: on
                      ? [
                          BoxShadow(
                            color: theme.dark ? const Color(0x4d000000) : const Color(0x1a141413),
                            offset: Offset(0, px),
                            blurRadius: px,
                          ),
                        ]
                      : null,
                ),
                child: TapIconView(widget.icon, size: 16 * px, color: on || _hover ? c.fg : c.mutedFg),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
