// 「搜索会话与操作」（電腦上 ⌘K，手機從會話欄頂上的搜尋鈕打開）：用同一個搜尋框切換會話與執行動作。對應
// web/src/Palette.tsx 與 App.tsx 的 paletteItems，樣式照 styles.css 的「搜尋」與 sidebarNav.css 的 `.palette-*`；數字照網頁端
// 手機版量的（app/tool/spec/pages.mjs 的 palette 情境）。手機上貼著頂端（左右 8、上面讓開狀態列），電腦上是畫面 12% 高的
// 地方、寬到 600；背後的遮罩點了收起，Esc 也收起。上下鍵移動選中的一列，回車執行；手指滑過的那一列跟著變成選中。
// 電腦上：固定的尺寸照網頁端的 CSS 像素（app/tool/spec/measure.mjs 的 palette 情境、desktop），右邊標快捷鍵（有快捷鍵的
// 不畫回車圖示），最下面一行快捷鍵提示，搜尋時多「上一个／下一个会话」。
// 設定的各個分類只在搜尋時出現（打「字体」找到外观），點了打開設定的那一類。
import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/models.dart';
import '../logic/agent_kinds.dart';
import '../logic/format.dart';
import '../logic/palette.dart';
import '../logic/seen.dart';
import '../logic/session_keys.dart';
import '../logic/session_list.dart';
import '../logic/session_order.dart';
import '../logic/team.dart' show TeamSummary, teamSummaryText, teamWatchdogSupported;
import '../logic/team_session.dart' show excludeTeamSessions;
import '../platform/window_chrome.dart';
import '../logic/settings_nav.dart'
    show
        PluginPageMeta,
        SectionId,
        sectionKeywords,
        sectionOrderFor,
        usagePricesItem,
        withConnectionGuidanceSetting,
        withDirectServersSetting,
        withKernelPoolSetting,
        withMemorySettings,
        withNotifyChannelsSetting,
        withPluginPages;
import '../logic/title.dart';
import '../state/member_limits.dart' show supportsMemberLimits;
import '../state/servers.dart' show directConnect;
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_icon.dart';
import '../ui/controls.dart' show TouchHitPad, mix;
import '../ui/cursor_blink.dart';
import '../ui/glyph.dart';
import '../ui/icon.dart';
import '../ui/ui_scale.dart';
import '../platform/text_input.dart';
import 'settings/settings.dart' show sectionIcons;

/// 一項：名稱、第二行的說明（會話的語氣色）、圖示（會話是 CLI 圖示加狀態點）、關鍵字、分組（動作、會話，兩組之間一條
/// 線）、只在搜尋時出現、右邊的未讀點。
class PaletteItem {
  const PaletteItem({
    required this.id,
    required this.label,
    required this.run,
    this.detail,
    this.icon,
    this.session,
    this.keywords,
    this.group = PaletteGroup.action,
    this.searchOnly = false,
    this.tone,
    this.unread = false,
    this.shortcut,
    this.badge,
    this.initialFocus = false,
  });

  final String id;
  final String label;
  final String? detail;
  final TapIcon? icon;

  /// 會話：圖示畫它的 CLI 與狀態點。
  final Session? session;
  final String? keywords;
  final PaletteGroup group;
  final bool searchOnly;
  final RowTone? tone;
  final bool unread;

  /// 右邊標的快捷鍵（電腦，像 Linear 的選單），讓人記得下次可以直接按。
  final String? shortcut;

  /// 額外標示膠囊（例如團隊會話的「团队名 · 成员名」）。
  final String? badge;

  /// 空查詢首屏的預設聚焦項（上一個會話，`⌘K → Enter` 秒切）。
  final bool initialFocus;
  final VoidCallback run;
}

enum PaletteGroup { session, action }

/// 清單的項目（App.tsx 的 paletteItems）：新会话、下一个等你或有新回复的会话（搜尋時才列）、上一个／下一个会话（電腦，搜尋
/// 時才列）、搜索所有对话、用量统计、标注这个画面、本机、历史对话、复制当前输出、已隐藏的会话、收起／展开侧栏（電腦）、设置、
/// 設定的各個分類（搜尋時才列；[pluginPages] 是在作用的插件的設定頁），接著是會話（最近打開過的在前，正在看的排最後）。
/// 沒給的動作不列。[order] 是會話欄由上而下的順序（切換會話照它走；沒給時照清單的順序）。電腦上（[desktop]）右邊標快捷鍵
/// （[mac] 時寫 ⌘、⌥、⇧）。
List<PaletteItem> paletteItems({
  required Workspace workspace,
  required String? activeId,
  required List<String> recent,
  required int now,
  required VoidCallback onNew,
  required ValueChanged<String> onSelect,
  required VoidCallback onSearch,
  VoidCallback? onUsage,
  VoidCallback? onUsagePrices,
  VoidCallback? onAnnotate,
  VoidCallback? onMachine,
  VoidCallback? onHistory,
  VoidCallback? onCopy,
  VoidCallback? onHidden,
  VoidCallback? onSwitchServer,
  VoidCallback? onSettings,
  ValueChanged<SectionId>? onSection,
  List<PluginPageMeta> pluginPages = const [],
  NavOrder? order,
  bool desktop = false,
  bool mac = false,
  bool? sidebar,
  VoidCallback? onSidebar,
  bool allowDirectServers = directConnect,
  String? activeTeamId,
  ValueChanged<TeamSummary>? onSelectTeam,
}) {
  final sessions = workspace.sessions;
  final local = workspace.spaces.firstOrNull;
  final active = activeId == null ? null : workspace.session(activeId);
  final all = order?.all ?? visibleSessions(sessions, activeId);
  String hint(List<String> keys) => keyHint(keys, mac: mac);
  final items = <PaletteItem>[];

  // 首屏置頂：待處理／最近切換的會話與活躍團隊（空查詢時預設展示前 5 項，並聚焦上一個會話實現 ⌘K → Enter 秒切）。
  final pinned = order?.pinned ?? const <Session>[];
  final teamIndex = workspace.teamIndex;
  final recentOrdered = byRecent(visibleSessions(sessions, activeId), recent, activeId);
  final prevSessionId =
      recent.where((id) => id != activeId && workspace.session(id) != null).firstOrNull ??
      recentOrdered.where((s) => s.id != activeId).firstOrNull?.id;

  // 將待處理會話排在最前，同時保留最近切換順序（正在看的維持靠後）。
  final orderedSessions = [
    for (final s in recentOrdered)
      if (s.id != activeId && needsYou(s)) s,
    for (final s in recentOrdered)
      if (s.id == activeId || !needsYou(s)) s,
  ];

  // 活躍團隊（有待批告警的優先，再按活躍成員數）。
  final activeTeams = onSelectTeam == null
      ? const <TeamSummary>[]
      : ([...workspace.teams]..sort((a, b) {
          final aActive = a.id == activeTeamId ? 1 : 0;
          final bActive = b.id == activeTeamId ? 1 : 0;
          if (aActive != bActive) return aActive - bActive;
          final aSpace = workspace.spaces.where((sp) => sp.teams.any((t) => t.id == a.id)).firstOrNull;
          final bSpace = workspace.spaces.where((sp) => sp.teams.any((t) => t.id == b.id)).firstOrNull;
          final aAlerts = a.alertCountFor(watchdogEnabled: teamWatchdogSupported(aSpace?.capabilities ?? const {}));
          final bAlerts = b.alertCountFor(watchdogEnabled: teamWatchdogSupported(bSpace?.capabilities ?? const {}));
          if (aAlerts != bAlerts) return bAlerts - aAlerts;
          return b.activeMembers.where((m) => m.isRunning).length - a.activeMembers.where((m) => m.isRunning).length;
        }));

  for (final session in orderedSessions) {
    final project = workspace.projects.where((item) => item.id == session.projectId).firstOrNull;
    final serverName = session.server == null
        ? null
        : workspace.groups.where((space) => space.group == session.server).firstOrNull?.remote?.name;
    final unread = session.id != activeId && isUnread(session);
    final status = rowStatus(session, now, unread);
    final agents = workspace.spaceOf(session.id)?.agents ?? const [];
    final slot = pinned.indexWhere((item) => item.id == session.id);
    // 命令面板裡每個項目就是會話本身，只用嚴格索引標示團隊，避免誤把接續過團隊對話的一般會話標成團隊。
    final teamInfo = teamIndex[session.id];
    items.add(
      PaletteItem(
        id: 's-${session.id}',
        label: displayTitle(session),
        detail: [
          if (session.id == activeId) '当前',
          status?.text ?? agentNameOf(session.agent, agents),
          if ((serverName ?? '').isNotEmpty) serverName!,
          if ((project?.name ?? '').isNotEmpty) project!.name,
        ].join(' · '),
        badge: teamInfo?.label,
        tone: status?.tone,
        unread: unread,
        session: session,
        group: PaletteGroup.session,
        initialFocus: prevSessionId != null && session.id == prevSessionId,
        keywords: [
          session.title,
          session.agent,
          serverName ?? '',
          project?.path ?? '',
          if (teamInfo != null) '${teamInfo.teamName} ${teamInfo.resolvedMemberName} 团队 team',
        ].join(' '),
        shortcut: desktop && slot >= 0 && slot < 9 ? hint(['mod', '${slot + 1}']) : null,
        run: () => onSelect(session.id),
      ),
    );
  }

  for (final team in activeTeams) {
    final teamSpace = workspace.spaces.where((sp) => sp.teams.any((t) => t.id == team.id)).firstOrNull;
    final canWatchdog = teamSpace != null && teamWatchdogSupported(teamSpace.capabilities);
    final alerts = team.alertCountFor(watchdogEnabled: canWatchdog);
    items.add(
      PaletteItem(
        id: 'team-${team.id}',
        label: team.name,
        detail: [if (team.id == activeTeamId) '当前', teamSummaryText(team, watchdogEnabled: canWatchdog)].join(' · '),
        badge: '团队协作',
        icon: TapIcon.messagesSquare,
        tone: alerts > 0 ? RowTone.attention : null,
        group: PaletteGroup.session,
        keywords: '${team.name} 团队 team 协作',
        run: () => onSelectTeam!(team),
      ),
    );
  }

  // 下方精簡 4 個高頻操作（空查詢首屏可見）：新会话、搜索所有对话、用量统计（或本机）、设置；其餘動作保留於搜尋時命中。
  final hasUsage = onUsage != null && local?.capabilities['usage'] == true;
  items.add(
    PaletteItem(
      id: 'new',
      label: '新会话',
      icon: TapIcon.plus,
      keywords: 'new session xin',
      shortcut: desktop ? hint(['alt', 'N']) : null,
      run: onNew,
    ),
  );
  // 切換會話的快捷鍵：搜尋「下一个」「快捷键」時找得到（預設清單留給會話）。
  final callers = all.where((session) => session.id != activeId && calling(session)).length;
  if (callers > 0) {
    items.add(
      PaletteItem(
        id: 'calling',
        label: '下一个等你或有新回复的会话',
        detail: '$callers 个',
        icon: TapIcon.bellRing,
        keywords: 'next waiting unread dengni xinhuifu 快捷键 shortcut',
        shortcut: desktop ? hint(['alt', 'shift', '↓']) : null,
        searchOnly: true,
        run: () {
          final id = nextCalling(all, activeId, 1);
          if (id != null) onSelect(id);
        },
      ),
    );
  }
  if (desktop) {
    for (final (delta, label, icon, key) in [
      (-1, '上一个会话', TapIcon.arrowUp, '↑'),
      (1, '下一个会话', TapIcon.arrowDown, '↓'),
    ]) {
      items.add(
        PaletteItem(
          id: delta < 0 ? 'prev' : 'next',
          label: label,
          icon: icon,
          keywords: '${delta < 0 ? 'previous up shang' : 'next down xia'} session switch qiehuan 切换 快捷键 shortcut',
          shortcut: hint(['alt', key]),
          searchOnly: true,
          run: () {
            final id = stepSession(all, order?.visible ?? {for (final session in all) session.id}, activeId, delta);
            if (id != null) onSelect(id);
          },
        ),
      );
    }
  }
  items.add(
    PaletteItem(
      id: 'search-sessions',
      label: '搜索所有对话',
      detail: '提问、回复与改过的文件',
      icon: TapIcon.textSearch,
      keywords: 'search find full text sousuo quanwen 全文 搜索',
      shortcut: desktop ? hint(['mod', 'shift', 'F']) : null,
      run: onSearch,
    ),
  );
  if (hasUsage) {
    items.add(
      PaletteItem(
        id: 'usage',
        label: '用量统计',
        icon: TapIcon.chartColumn,
        keywords: 'usage token cost yongliang',
        run: onUsage,
      ),
    );
  }
  final openPrices = onUsagePrices ?? onUsage;
  if (openPrices != null && local?.capabilities['usage'] == true && local?.capabilities['prices'] != false) {
    items.add(
      PaletteItem(
        id: 'usage-prices',
        label: usagePricesItem.label,
        detail: '用量统计 · API 标价同步与内置价格表',
        icon: TapIcon.tag,
        keywords: 'usage settings ${usagePricesItem.keywords}',
        searchOnly: true,
        run: openPrices,
      ),
    );
  }
  if (onAnnotate != null && active?.running == true) {
    items.add(
      PaletteItem(
        id: 'self-annotate',
        label: '标注这个画面',
        detail: '截取 Tap-Code 的画面，在图上标注后放进输入框',
        icon: TapIcon.mousePointerClick,
        keywords: 'annotate mark screenshot feedback ui biaozhu 标注 截图 反馈 画面',
        searchOnly: true,
        run: onAnnotate,
      ),
    );
  }
  if (onMachine != null) {
    items.add(
      PaletteItem(
        id: 'machine',
        label: '本机',
        icon: TapIcon.cpu,
        keywords: 'machine cpu memory process resource 内存 进程 资源 占用 本机 benji',
        searchOnly: hasUsage,
        run: onMachine,
      ),
    );
  }
  if (onHistory != null && local?.capabilities['history'] == true) {
    items.add(
      PaletteItem(
        id: 'history',
        label: '历史对话',
        icon: TapIcon.history,
        keywords: 'history resume lishi',
        searchOnly: true,
        run: onHistory,
      ),
    );
  }
  if (onCopy != null && active != null) {
    items.add(
      PaletteItem(
        id: 'copy',
        label: '复制当前输出',
        icon: TapIcon.copy,
        keywords: 'copy output',
        searchOnly: true,
        run: onCopy,
      ),
    );
  }
  final hidden = excludeTeamSessions(hiddenSessions(sessions), teamIndex).length;
  if (onHidden != null && hidden > 0) {
    items.add(
      PaletteItem(
        id: 'hidden',
        label: '已隐藏的会话',
        detail: '$hidden 个',
        icon: TapIcon.eyeOff,
        keywords: 'hidden archive yincang',
        searchOnly: true,
        run: onHidden,
      ),
    );
  }
  if (desktop && sidebar != null && onSidebar != null) {
    items.add(
      PaletteItem(
        id: 'sidebar',
        label: sidebar ? '收起侧栏' : '展开侧栏',
        icon: TapIcon.panelLeft,
        keywords: 'sidebar',
        shortcut: hint(['mod', 'B']),
        searchOnly: true,
        run: onSidebar,
      ),
    );
  }
  if (onSwitchServer != null && allowDirectServers && workspace.servers.list.length > 1) {
    items.add(
      PaletteItem(
        id: 'switch-server',
        label: '切换服务器',
        icon: TapIcon.server,
        keywords: 'switch server qiehuan fuwuqi 服务器',
        searchOnly: true,
        run: onSwitchServer,
      ),
    );
  }
  if (onSettings != null) {
    items.add(
      PaletteItem(
        id: 'settings',
        label: '设置',
        icon: TapIcon.settings,
        keywords: 'settings font notification shezhi',
        run: onSettings,
      ),
    );
  }
  // 設定的各個分類（網頁端 Settings.tsx 的 settingsPaletteItems）：只在搜尋時出現（例如打「字体」找到外观），點了打開設定
  // 的那一類；在作用的插件的設定頁（它的設定項名稱）也搜得到。
  if (onSection != null) {
    final info = local?.info;
    final caps = info?.capabilities ?? local?.capabilities;
    final hasGuard = (info?.hasMemoryGuard ?? false) || caps?['memoryGuard'] == true;
    final hasLimits = supportsMemberLimits(caps);
    final hasChannels = info?.can('notifyChannels') ?? (caps?['notifyChannels'] != false);
    final guidance = (info?.can('connectionGuidance') ?? false) || caps?['connectionGuidance'] == true;
    final hasPool = (info?.can('kernelPool') ?? false) || caps?['kernelPool'] == true;
    final allSections = withKernelPoolSetting(
      hasPool,
      withConnectionGuidanceSetting(
        guidance,
        withDirectServersSetting(
          allowDirectServers,
          withMemorySettings(
            withNotifyChannelsSetting(hasChannels, withPluginPages(pluginPages)),
            memoryGuard: hasGuard,
            memberLimits: hasLimits,
          ),
        ),
      ),
    );
    for (final id in sectionOrderFor(
      directServers: allowDirectServers,
      connectionGuidance: guidance,
      kernelPool: hasPool,
    )) {
      final section = allSections[id]!;
      items.add(
        PaletteItem(
          id: 'settings-${id.name}',
          label: section.label,
          detail: '设置 · ${section.detail}',
          icon: sectionIcons[id],
          keywords: 'settings ${sectionKeywords(id, allSections)}',
          searchOnly: true,
          run: () => onSection(id),
        ),
      );
    }
  }
  return items;
}

/// 「搜索会话与操作」底部的快捷鍵提示（電腦）：切換會話、等你或新回复，有置頂的會話時加上 ⌘1–9。
List<(String, String)> paletteHints({required bool mac, required bool pinned}) => [
  (keyHint(['alt', '↑↓'], mac: mac), '切换会话'),
  (keyHint(['alt', 'shift', '↑↓'], mac: mac), '等你或新回复'),
  if (pinned) (keyHint(['mod', '1–9'], mac: mac), '置顶的会话'),
];

/// 打開「搜索会话与操作」。[onSearchAll] 有給時，打了字最後多一列「在所有对话里搜索」（搜對話的內容）。
/// [hints] 是底部一行快捷鍵提示（電腦上才有，[paletteHints]）。
Future<void> showPalette(
  BuildContext context, {
  required List<PaletteItem> items,
  ValueChanged<String>? onSearchAll,
  List<(String, String)> hints = const [],
  int? now,
}) {
  final theme = TapTheme.of(context);
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '',
    // 暖黑遮罩對齊面板浮層標準（sheet.dart）：淺色 #141413 30%、深色黑色 55%。
    barrierColor: theme.dark ? const Color(0x8c000000) : const Color(0x4d141413),
    transitionDuration: const Duration(milliseconds: 250),
    transitionBuilder: (context, animation, secondary, child) {
      final curved = CurvedAnimation(parent: animation, curve: tapEase, reverseCurve: Curves.easeIn);
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(scale: Tween(begin: 0.96, end: 1.0).animate(curved), child: child),
      );
    },
    pageBuilder: (context, animation, secondary) => TapTheme(
      colors: theme.colors,
      shadows: theme.shadows,
      dark: theme.dark,
      tones: theme.tones,
      look: theme.look,
      child: DefaultTextStyle(
        style: TextStyle(
          color: theme.colors.fg,
          fontSize: 13,
          fontFamily: TapText.sansFamily,
          fontFamilyFallback: TapText.sansFallback,
          decoration: TextDecoration.none,
          leadingDistribution: TextLeadingDistribution.even,
        ),
        child: Palette(
          items: items,
          onSearchAll: onSearchAll,
          hints: hints,
          onClose: () => Navigator.of(context).pop(),
        ),
      ),
    ),
  );
}

class Palette extends StatefulWidget {
  const Palette({super.key, required this.items, required this.onClose, this.onSearchAll, this.hints = const []});

  final List<PaletteItem> items;
  final VoidCallback onClose;
  final ValueChanged<String>? onSearchAll;

  /// 底部一行快捷鍵提示（鍵帽與說明成對），讓人知道不必打開這裡也能切換。
  final List<(String, String)> hints;

  @override
  State<Palette> createState() => _PaletteState();
}

class _PaletteState extends State<Palette> {
  final _query = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  var _active = 0;
  final _rows = <int, GlobalKey>{};

  @override
  void initState() {
    super.initState();
    _active = _initialActiveIndex(_matches);
    _query.addListener(() {
      setState(() {
        _active = _query.text.trim().isEmpty ? _initialActiveIndex(_matches) : 0;
      });
    });
  }

  int _initialActiveIndex(List<PaletteItem> list) {
    final preferred = list.indexWhere((item) => item.initialFocus);
    return preferred >= 0 ? preferred : 0;
  }

  @override
  void dispose() {
    _query.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  List<PaletteItem> get _matches {
    final words = paletteWords(_query.text);
    final found = [
      for (final item in widget.items)
        if (paletteMatch(
          words,
          label: item.label,
          detail: item.detail,
          keywords: item.keywords,
          searchOnly: item.searchOnly,
        ))
          item,
    ];
    // 空查詢首屏：頂部「待處理／最近切換會話與活躍團隊」收斂為前 5 筆（保留預設聚焦項），下方緊接精簡 4 個高頻操作。
    if (words.isEmpty) {
      final topSessions = <PaletteItem>[];
      final actions = <PaletteItem>[];
      PaletteItem? preferred;
      for (final item in found) {
        if (item.group == PaletteGroup.session) {
          if (item.initialFocus) preferred = item;
          if (topSessions.length < 5) topSessions.add(item);
        } else {
          actions.add(item);
        }
      }
      if (preferred != null && !topSessions.contains(preferred)) {
        if (topSessions.length >= 5) topSessions.removeLast();
        topSessions.add(preferred);
      }
      return [...topSessions, ...actions];
    }
    final text = _query.text.trim();
    final searchAll = widget.onSearchAll;
    if (searchAll != null && text.isNotEmpty) {
      found.add(
        PaletteItem(
          id: 'search-all',
          label: '在所有对话里搜索「$text」',
          detail: '提问、回复与改过的文件，包括已经结束的对话',
          icon: TapIcon.textSearch,
          run: () => searchAll(text),
        ),
      );
    }
    return found;
  }

  void _run(PaletteItem? item) {
    if (item == null) return;
    widget.onClose();
    item.run();
  }

  void _move(int delta, int count) {
    setState(() => _active = paletteStep(_active, delta, count));
    // 依上下方向對應 keepVisibleAtStart / keepVisibleAtEnd，避免往上捲時選中項被貼到底部。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final row = _rows[_active]?.currentContext;
      if (row != null) {
        unawaited(
          Scrollable.ensureVisible(
            row,
            alignmentPolicy: delta < 0
                ? ScrollPositionAlignmentPolicy.keepVisibleAtStart
                : ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          ),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final mobile = UiScale.mobileOf(context);
    // 網頁端的固定 CSS 像素：電腦（滑鼠）上乘 desktopPx（整個畫面放大 14/13 之後剛好），觸控照原數。
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final size = MediaQuery.sizeOf(context);
    final padding = MediaQuery.paddingOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final matches = _matches;
    final active = matches.isEmpty ? 0 : _active.clamp(0, matches.length - 1);
    // 手機：貼著頂端、左右 8，清單最高到可視範圍減 96；電腦：寬 600（不超過畫面減 24）、上面留畫面高的 12%，清单最高
    // min(420, 60%)。Mac 窄視窗（< 768）切換為手機排法且非全螢幕時，讓開頂端紅黃綠按鈕高度。
    final chromeHeight = WindowChrome.heightOf(context);
    final mobileTop = math.max(math.max(8.0, padding.top), chromeHeight > 0 ? chromeHeight + 4.0 : 0.0);
    final top = mobile ? mobileTop : size.height * 0.12;
    final width = mobile ? size.width - 16 : math.min(600 * px, size.width - 24 * px);
    final listMax = mobile ? size.height - keyboard - 96 - (top - 8) : math.min(420 * px, size.height * 0.6);
    final panel = Container(
      width: width,
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: px),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * 14 / 12 * px),
        boxShadow: TapTheme.of(context).shadows.shadowOverlay,
      ).withInset(TapTheme.of(context).shadows.overlayInset),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 搜尋列（`.palette-search`）：50 高、左右 14，放大鏡、輸入框、「Esc」，底下一條線。
          Container(
            height: 50 * px,
            padding: EdgeInsets.symmetric(horizontal: 14 * px),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: c.border, width: px),
              ),
            ),
            child: Row(
              spacing: 10 * px,
              children: [
                TapIconView(TapIcon.search, size: 17 * px, color: c.mutedFg),
                Expanded(
                  child: Semantics(
                    label: '搜索会话、项目或操作',
                    textField: true,
                    child: CallbackShortcuts(
                      bindings: {
                        const SingleActivator(LogicalKeyboardKey.arrowDown): () => _move(1, matches.length),
                        const SingleActivator(LogicalKeyboardKey.arrowUp): () => _move(-1, matches.length),
                        const SingleActivator(LogicalKeyboardKey.escape): widget.onClose,
                      },
                      child: CupertinoTextField(
                        cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                        controller: _query,
                        focusNode: _focus,
                        autofocus: true,
                        decoration: null,
                        padding: EdgeInsets.symmetric(horizontal: 2 * px, vertical: px),
                        style: TapText.sans(13, height: 19.5, color: c.fg),
                        placeholder: '搜索会话、项目或操作',
                        placeholderStyle: TapText.sans(13, height: 19.5, color: c.mutedFg),
                        cursorColor: c.brand,
                        autocorrect: false,
                        enableSuggestions: platformEnableSuggestions(),
                        textInputAction: TextInputAction.go,
                        onSubmitted: (_) => _run(matches.isEmpty ? null : matches[active]),
                      ),
                    ),
                  ),
                ),
                if (_query.text.isNotEmpty)
                  TouchHitPad(
                    minWidth: mobile ? 36 : 0,
                    minHeight: mobile ? 36 : 0,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: '清除搜索内容',
                      excludeSemantics: true,
                      onTap: _query.clear,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            _query.clear();
                            _focus.requestFocus();
                          },
                          excludeFromSemantics: true,
                          child: Container(
                            width: 22 * px,
                            height: 22 * px,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(color: c.muted, shape: BoxShape.circle),
                            child: TapIconView(TapIcon.x, size: 12 * px, color: c.mutedFg),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (mobile)
                  TouchHitPad(
                    minHeight: 40,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: '取消',
                      excludeSemantics: true,
                      onTap: widget.onClose,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: widget.onClose,
                        excludeFromSemantics: true,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                          child: Text(
                            '取消',
                            style: TapText.sans(
                              13,
                              height: 18,
                              weight: FontWeight.w500,
                              letterSpacing: noSpacing,
                              color: c.mutedFg,
                            ),
                          ),
                        ),
                      ),
                    ),
                  )
                else
                  _Key('Esc', onTap: widget.onClose),
              ],
            ),
          ),
          Flexible(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: math.max(120, listMax)),
              child: SingleChildScrollView(
                controller: _scroll,
                padding: EdgeInsets.all(6 * px),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (matches.isEmpty)
                      Container(
                        constraints: BoxConstraints(minHeight: 42 * px),
                        alignment: Alignment.center,
                        child: Text('没有匹配的会话或操作', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
                      ),
                    for (final (index, item) in matches.indexed) ...[
                      if (index > 0 && item.group != matches[index - 1].group)
                        Container(
                          height: px,
                          margin: EdgeInsets.symmetric(vertical: 6 * px, horizontal: 4 * px),
                          color: c.border,
                        ),
                      _Row(
                        key: _rows.putIfAbsent(index, GlobalKey.new),
                        item: item,
                        active: index == active,
                        onHover: () {
                          if (_active != index) setState(() => _active = index);
                        },
                        onTap: () => _run(item),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          // 底部的快捷鍵提示（`.palette-hints`，電腦）：上面一條線，上下 8、左右 14，一對一對隔 16（換行時上下隔 4）。
          if (widget.hints.isNotEmpty)
            Container(
              padding: EdgeInsets.symmetric(vertical: 8 * px, horizontal: 14 * px),
              decoration: BoxDecoration(
                color: c.surface,
                border: Border(
                  top: BorderSide(color: c.border, width: px),
                ),
              ),
              child: Wrap(
                spacing: 16 * px,
                runSpacing: 4 * px,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final (keys, label) in widget.hints)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 6 * px,
                      children: [
                        _Key(keys),
                        Text(label, style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
                      ],
                    ),
                ],
              ),
            ),
        ],
      ),
    );
    return Semantics(
      scopesRoute: true,
      namesRoute: true,
      explicitChildNodes: true,
      label: '搜索会话与操作',
      child: Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: EdgeInsets.only(top: top),
          child: panel,
        ),
      ),
    );
  }
}

/// 鍵帽（`kbd`）：等寬字 11×縮放、行高 17、1 的框、圓角 5、左右 5。有 [onTap] 的是「关闭」（搜尋列右邊的 Esc）。
class _Key extends StatelessWidget {
  const _Key(this.text, {this.onTap});

  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final key = Container(
      height: 19 * px,
      padding: EdgeInsets.symmetric(horizontal: 5 * px),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: theme.dark ? mix(c.fg, 0.06, c.panelBg) : c.surface,
        border: Border.all(color: c.border, width: px),
        borderRadius: BorderRadius.circular(TapSizes.radiusXs * px),
      ),
      child: Text(
        text,
        style: TapText.mono(10.2143, height: 17 * px, color: c.mutedFg),
      ).copyWithFeatures(),
    );
    final onTap = this.onTap;
    if (onTap == null) return key;
    return Semantics(
      container: true,
      button: true,
      label: '关闭',
      onTap: onTap,
      excludeSemantics: true,
      child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: key),
    );
  }
}

extension on Text {
  /// 數字等寬（`font-variant-numeric: tabular-nums`）。
  Text copyWithFeatures() => Text(data!, style: style?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]));
}

/// 一列（`.palette-list li`）：至少 42 高、上下 6 左右 10、圓角 8；選中的是 --muted 的底與右邊的回車圖示。
class _Row extends StatelessWidget {
  const _Row({super.key, required this.item, required this.active, required this.onHover, required this.onTap});

  final PaletteItem item;
  final bool active;
  final VoidCallback onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final detail = item.detail;
    final tone = switch (item.tone) {
      RowTone.busy || RowTone.done => c.brand,
      RowTone.attention => mix(c.warning, 0.75, c.fg),
      _ => c.mutedFg,
    };
    final activeBg = dark ? c.muted : c.surface;
    final session = item.session;
    final shortcut = item.shortcut;
    final badge = item.badge;
    return Semantics(
      container: true,
      button: true,
      selected: active,
      label: item.label,
      hint: [if (badge != null) '团队 $badge', ?detail, ?shortcut].where((part) => part.isNotEmpty).join(' · '),
      onTap: onTap,
      excludeSemantics: true,
      child: MouseRegion(
        onHover: (_) => onHover(),
        child: Listener(
          onPointerMove: (_) => onHover(),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Container(
              decoration: BoxDecoration(
                color: active ? activeBg : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
              ),
              child: Stack(
                children: [
                  if (active)
                    Positioned(
                      left: px,
                      top: 6 * px,
                      bottom: 6 * px,
                      width: 3 * px,
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: c.brand,
                            borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                          ),
                        ),
                      ),
                    ),
                  ConstrainedBox(
                    constraints: BoxConstraints(minHeight: 42 * px),
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: 6 * px, horizontal: 10 * px),
                      child: Row(
                        spacing: 10 * px,
                        children: [
                          SizedBox(
                            width: 20 * px,
                            child: Center(
                              child: session != null
                                  ? _SessionIcon(session: session, ringColor: active ? activeBg : c.panelBg)
                                  : TapIconView(
                                      item.icon ?? TapIcon.circle,
                                      size: 16 * px,
                                      color: active ? c.brand : c.mutedFg,
                                    ),
                            ),
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.label,
                                  maxLines: 1,
                                  softWrap: false,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(
                                    12.5357,
                                    height: 18.8036,
                                    weight: active ? FontWeight.w600 : FontWeight.w500,
                                    color: c.fg,
                                  ),
                                ),
                                if (badge != null && badge.isNotEmpty)
                                  Padding(
                                    padding: EdgeInsets.only(top: 1 * px, bottom: 1 * px),
                                    child: Align(
                                      alignment: AlignmentDirectional.centerStart,
                                      child: Container(
                                        padding: EdgeInsets.symmetric(horizontal: 6 * px, vertical: 1 * px),
                                        decoration: BoxDecoration(
                                          color: c.brandSoft,
                                          borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * px),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          spacing: 4 * px,
                                          children: [
                                            TapIconView(TapIcon.messagesSquare, size: 11 * px, color: c.brand),
                                            Flexible(
                                              child: Text(
                                                badge,
                                                maxLines: 1,
                                                softWrap: false,
                                                overflow: TextOverflow.ellipsis,
                                                style: TapText.sans(10.6786, height: 15.5, color: c.brand),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                if (detail != null && detail.isNotEmpty)
                                  Text(
                                    detail,
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: TapText.sans(11.1429, height: 16.7143, color: tone),
                                  ),
                              ],
                            ),
                          ),
                          if (item.unread)
                            Semantics(
                              label: '有新回复',
                              child: Container(
                                width: 7 * px,
                                height: 7 * px,
                                decoration: BoxDecoration(color: c.brandFill, shape: BoxShape.circle),
                              ),
                            ),
                          // 有快捷鍵的項目不再加回車圖示：上下移動時右邊的字不會左右跳。
                          if (shortcut != null)
                            _Key(shortcut)
                          else if (active)
                            TapIconView(TapIcon.cornerDownLeft, size: 14 * px, color: c.brand),
                        ],
                      ),
                    ),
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

/// 會話的圖示（`.palette-agent`）：18 見方的 CLI 圖示，右下角是狀態點（外面一圈 2 的底色，與所在列底色一致）。
class _SessionIcon extends StatelessWidget {
  const _SessionIcon({required this.session, required this.ringColor});

  final Session session;
  final Color ringColor;

  @override
  Widget build(BuildContext context) {
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final now = DateTime.now().millisecondsSinceEpoch;
    final state = GlyphState.values.byName(sessionState(session, now).name);
    final busy = isSessionBusy(session, now);
    return SizedBox(
      width: 18 * px,
      height: 18 * px,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          AgentIcon(session.agent, size: 15 * px),
          Positioned(
            right: -3 * px,
            bottom: -2 * px,
            child: Container(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                boxShadow: [BoxShadow(color: ringColor, spreadRadius: 2 * px)],
              ),
              child: StateGlyph(state, busy: busy),
            ),
          ),
        ],
      ),
    );
  }
}
