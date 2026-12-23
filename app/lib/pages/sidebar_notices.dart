// 會話欄底部（手機是抽屜底部）的兩行提示，在「新会话」與底部列上面，不浮在任何東西上面、不擋住會話：
// - 更新（web/src/UpdateNotice.tsx，寫什麼見 lib/logic/update.dart 的 noticeOf）：頻道有新版時寫「新版本 0.2.1」與「下载」；
//   下載時寫幾成；下載好了寫「重新启动」（後端有改，按了就地問一句）或「应用」（只換前端）；換版本時寫進度與用了多久；
//   沒成功寫原因與「查看」。點左邊的字打開設定的「关于与更新」。
// - 對話解析（web/src/ParserNotice.tsx）：「Claude Code 的记录中有 2 种未识别」與「忽略」；點字打開設定的「对话解析」裡那個
//   CLI。忽略後同一組種類不再提示、出現新的種類時再提示（記在這台，見 lib/logic/parser_notice.dart）。
// - 原生版（iOS、macOS、Android、Windows）的客户端有新版本時不另佔一行：設定鍵上一個小點（[SettingsUpdateHint]），設定的「客户端」寫新版本與「下载」。
// - 網頁版：部署了新版、這一頁還沒換（web/src/Sidebar.tsx 的 UpdateReady，資料見 lib/state/client_update.dart）：「网页客户端可更新」
//   與「重新载入」，放在最上面；在 iPhone、iPad 的 Safari 裡建議添加到主屏幕（web/src/HomeScreenNotice.tsx，見 lib/logic/home_screen.dart），
//   放在最下面。
// 資料由 lib/state/notice_feeds.dart 定時讀。樣式照 styles.css 的 .update-notice（觸控至少 48 高、按鈕 36 高；滑鼠至少 44、
// 字那一塊 32、按鈕 28）；數字照網頁端量的（app/tool/spec/sidebar.mjs 的 nav 情境 UPDATE=、PARSER=）。
// App 的不同（同設定的「关于与更新」）：只換前端時按鈕寫「应用」（網頁端「刷新」）；這台按的換版本做完不重新載入，照新的
// 摘要寫（App 不是那台給的頁面）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../api/api.dart' show ApiError;
import '../api/models.dart' show Session;
import '../logic/agent_kinds.dart' show agentNameOf;
import '../logic/backend_info.dart' show BackendInfo;
import '../logic/compat.dart' show CompatAssessment;
import '../logic/home_screen.dart';
import '../logic/parser_notice.dart';
import '../logic/transcript.dart' show duration;
import '../logic/update.dart';
import '../logic/update_all.dart'
    show UpdateAllDisplayPhase, UpdateAllSidebarKind, UpdateAllViewState, resolveUpdateAllView;
import '../platform/page.dart' as page;
import '../platform/platform.dart' show isWebApp;
import '../state/client_update.dart';
import '../state/direct_client_updater.dart';
import '../state/self_update.dart';
import '../state/notice_feeds.dart';
import '../state/service_manager.dart';
import '../state/prefs.dart';
import '../state/update_all_controller.dart' show UpdateAllController, resolveNativeClientsForUpdateAll;
import '../state/web_update_feed.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/title_tip.dart';
import '../ui/ui_scale.dart';
import 'session/topbar.dart' show UpdateDot;
import 'settings/update_all_banner.dart' show updateAllClientKindOf;
import 'update_all_sidebar_notice.dart' show UpdateAllSidebarNotice;

/// 網頁端的固定 CSS 像素：電腦上乘 desktopPx（整個畫面放大過）。
double _pxOf(BuildContext context) => UiScale.touchOf(context) ? 1.0 : desktopPx;

/// 字（`.update-notice-text`：12.5×縮放、行高 1.4）。
TextStyle _text(Color color) => TapText.sans(11.6071, height: 16.25, color: color);

/// 側欄底部 4 類系統通知的單槽優先隊列（ClientUpdateRow > UpdateNotice > ParserNotice > HomeScreenNotice）：
/// 預設只佔單槽（≤42px）展示最高優先級 1 條；多於 1 條時右側顯示 `1/N ▾` 按鈕可點擊展開／收起全部。
class SidebarNoticeSlot extends StatefulWidget {
  const SidebarNoticeSlot({
    super.key,
    required this.clientUpdate,
    this.updateFeed,
    this.parserFeed,
    required this.sessions,
    required this.now,
    required this.prefs,
    this.bootedAt,
    required this.onOpenUpdate,
    required this.onOpenParser,
    this.serverCompat,
    this.compatDismissKey,
    this.suggestHomeScreen,
    this.serverInfo,
    this.serverConnected = true,
    this.updateAllController,
    this.updateAllBackendKey,
    this.updateAllView,
    this.onConfirmUpdateAll,
    this.onReloadUpdateAll,
  });

  final ClientUpdate clientUpdate;
  final UpdateFeed? updateFeed;
  final ParserFeed? parserFeed;
  final List<Session> sessions;
  final int now;
  final Prefs prefs;
  final int? bootedAt;
  final VoidCallback onOpenUpdate;
  final ValueChanged<String> onOpenParser;
  final CompatAssessment? serverCompat;
  final String? compatDismissKey;
  final bool? suggestHomeScreen;

  /// 目前所連根伺服器的 `/info` 與連線狀態：有 `capabilities.updateAll` 時即時算出單槽「全部更新」提示。
  final BackendInfo? serverInfo;
  final bool serverConnected;

  /// 與頁首共用的應用級「全部更新」控制器（離開設定頁後仍持續監聽更新並接續自身更新）。
  final UpdateAllController? updateAllController;
  final String? updateAllBackendKey;

  /// 測試或上層直接提供已算好的「全部更新」側欄視圖；未傳時由 [serverInfo] 與 [updateFeed] 自動推算。
  final UpdateAllViewState? updateAllView;

  /// 點擊側欄「全部更新」按鈕時打開「版本与更新」並直接展開確認。
  final VoidCallback? onConfirmUpdateAll;
  final VoidCallback? onReloadUpdateAll;

  @override
  State<SidebarNoticeSlot> createState() => _SidebarNoticeSlotState();
}

enum _NoticeSlotKind { client, compat, updateAll, update, parser, home }

class _SidebarNoticeSlotState extends State<SidebarNoticeSlot> {
  var _expanded = false;
  final _dismissedCompat = <String>{};

  bool get _suggestHome =>
      widget.suggestHomeScreen ??
      suggestHomeScreen(page.pageUserAgent, standalone: page.standalonePage, touchPoints: page.pageTouchPoints);

  List<Listenable> get _listenables => [
    widget.clientUpdate,
    widget.prefs,
    ?widget.updateFeed,
    ?widget.parserFeed,
    ?widget.updateAllController,
    if (widget.serverInfo?.updateAll == true) DirectClientUpdater.instance,
  ];

  UpdateAllViewState? _effectiveUpdateAllView() {
    if (widget.updateAllView != null) return widget.updateAllView;
    final info = widget.serverInfo;
    if (info == null || !info.updateAll) return null;
    final summary = widget.updateFeed?.summary;
    final all = summary?.all;
    if (all == null) return null;
    final nativeClients = resolveNativeClientsForUpdateAll(
      web: isWebApp,
      info: info,
      plan: all.plan,
      coreLatest: summary?.latest,
      ownBuild: ownClientBuild,
      updater: DirectClientUpdater.instance,
    );
    final ctrl = widget.updateAllController;
    if (ctrl != null) {
      return ctrl.buildView(
        info: info,
        summary: all,
        connected: widget.serverConnected,
        nowMs: widget.now,
        clientForPlan: nativeClients.planned,
      );
    }
    final dismissedRunId = widget.updateAllBackendKey == null
        ? null
        : widget.prefs.updateAllDismissedRun(widget.updateAllBackendKey!);
    return resolveUpdateAllView(
      capabilitySupported: true,
      serverAll: all,
      clientKind: updateAllClientKindOf(web: isWebApp),
      ownClientVersion: ownClientVersion,
      clientForPlan: nativeClients.planned,
      connected: widget.serverConnected,
      nowMs: widget.now,
      dismissedRunId: dismissedRunId,
    );
  }

  bool get _showCompatNotice {
    final compat = widget.serverCompat;
    if (compat == null || !compat.isPartial) return false;
    final key = widget.compatDismissKey ?? '';
    return key.isEmpty || !_dismissedCompat.contains(key);
  }

  List<_NoticeSlotKind> _activeKinds(UpdateAllViewState? allView) {
    final result = <_NoticeSlotKind>[];
    final allRunning = allView?.phase == UpdateAllDisplayPhase.running;
    if (widget.clientUpdate.ready && !allRunning) result.add(_NoticeSlotKind.client);
    if (_showCompatNotice) result.add(_NoticeSlotKind.compat);
    if (allView != null && allView.sidebarKind != UpdateAllSidebarKind.none) {
      result.add(_NoticeSlotKind.updateAll);
    } else if (allView == null || !allView.supported) {
      final updateFeed = widget.updateFeed;
      if (updateFeed != null && updateFeed.notice(widget.now) is! NoticeNone) {
        result.add(_NoticeSlotKind.update);
      }
    }
    final parserFeed = widget.parserFeed;
    if (parserFeed != null && parserNotice(parserFeed.briefs, widget.prefs.parserDismissed) != null) {
      result.add(_NoticeSlotKind.parser);
    }
    if (!widget.prefs.homeScreenDismissed && _suggestHome) {
      result.add(_NoticeSlotKind.home);
    }
    return result;
  }

  Widget _buildKind(_NoticeSlotKind kind, {UpdateAllViewState? allView, Widget? badge}) => switch (kind) {
    _NoticeSlotKind.client => ClientUpdateRow(update: widget.clientUpdate, trailingExtra: badge),
    _NoticeSlotKind.compat => _CompatNoticeRow(
      compat: widget.serverCompat!,
      onOpen: widget.onOpenUpdate,
      onDismiss: () {
        final key = widget.compatDismissKey;
        if (key != null && key.isNotEmpty) {
          setState(() => _dismissedCompat.add(key));
        }
      },
      trailingExtra: badge,
    ),
    _NoticeSlotKind.updateAll => UpdateAllSidebarNotice(
      view: allView!,
      onOpen: widget.onOpenUpdate,
      onConfirm: widget.onConfirmUpdateAll,
      onReload: widget.onReloadUpdateAll ?? widget.updateAllController?.confirmManualReload,
      trailingExtra: badge,
    ),
    _NoticeSlotKind.update => UpdateNotice(
      feed: widget.updateFeed!,
      sessions: widget.sessions,
      now: widget.now,
      prefs: widget.prefs,
      bootedAt: widget.bootedAt,
      onOpen: widget.onOpenUpdate,
      trailingExtra: badge,
    ),
    _NoticeSlotKind.parser => ParserNotice(
      feed: widget.parserFeed!,
      prefs: widget.prefs,
      onOpen: widget.onOpenParser,
      trailingExtra: badge,
    ),
    _NoticeSlotKind.home => HomeScreenNotice(
      prefs: widget.prefs,
      suggest: widget.suggestHomeScreen,
      trailingExtra: badge,
    ),
  };

  void _toggleExpanded() => setState(() => _expanded = !_expanded);

  Widget _slotBadge(BuildContext context, int count) {
    final c = TapTheme.colorsOf(context);
    final px = _pxOf(context);
    final touch = UiScale.touchOf(context);
    final text = _expanded ? '收起' : '1/$count';
    return TouchHitPad(
      minWidth: touch ? 36 : 0,
      minHeight: touch ? 36 : 0,
      child: FocusTap(
        onTap: _toggleExpanded,
        radius: TapSizes.radiusSm * px,
        child: Semantics(
          container: true,
          button: true,
          expanded: _expanded,
          label: _expanded ? '收起通知列表' : '共 $count 条通知，点击展开',
          excludeSemantics: true,
          onTap: _toggleExpanded,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleExpanded,
              excludeFromSemantics: true,
              child: Container(
                height: touch ? 26 : 22 * px,
                padding: EdgeInsets.symmetric(horizontal: 6 * px),
                decoration: BoxDecoration(
                  color: c.panelBg,
                  border: Border.all(color: c.border, width: px),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 2 * px,
                  children: [
                    Text(
                      text,
                      style: TapText.sans(
                        10.2,
                        height: 14.0,
                        weight: FontWeight.w500,
                        letterSpacing: noSpacing,
                        color: c.mutedFg,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                    TapIconView(_expanded ? TapIcon.chevronUp : TapIcon.chevronDown, size: 11 * px, color: c.mutedFg),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge(_listenables),
    builder: (context, _) {
      final allView = _effectiveUpdateAllView();
      final active = _activeKinds(allView);
      if (active.isEmpty) return const SizedBox.shrink();
      if (active.length == 1) {
        return _buildKind(active.first, allView: allView);
      }
      final badge = _slotBadge(context, active.length);
      if (!_expanded) {
        return _buildKind(active.first, allView: allView, badge: badge);
      }
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, kind) in active.indexed) _buildKind(kind, allView: allView, badge: i == 0 ? badge : null),
        ],
      );
    },
  );
}

/// 有新版本時那一行。
class UpdateNotice extends StatefulWidget {
  const UpdateNotice({
    super.key,
    required this.feed,
    required this.sessions,
    required this.now,
    required this.onOpen,
    this.prefs,
    this.bootedAt,
    this.webAppOverride,
    this.pageUriOverride,
    this.trailingExtra,
  });

  final UpdateFeed feed;

  /// 重新啟動前算有幾個會話會結束（沒有保管程序拿著的才會）。
  final List<Session> sessions;

  /// 現在（換版本用了多久照它算；會話欄每秒更新一次）。
  final int now;

  /// 打開設定的「关于与更新」：看更新說明、進度與紀錄。
  final VoidCallback onOpen;

  /// 本機偏好：與設定頁共用同一停止／卸載提交紀錄鍵，實現重整後仍鎖定、重開自動解除與子路徑一致鎖定。
  final Prefs? prefs;

  /// 該執行內核目前回報的啟動時間（`bootedAt`）：改變時不需打開設定頁即自動清除舊提交紀錄並解除鎖定。
  final int? bootedAt;

  /// 僅供測試覆寫網頁環境與目前頁面網址（含部署子路徑）。
  final bool? webAppOverride;
  final Uri? pageUriOverride;

  /// 單槽通知隊列附在最右側的「1/N ▾」切換角標。
  final Widget? trailingExtra;

  @override
  State<UpdateNotice> createState() => _UpdateNoticeState();
}

class _UpdateNoticeState extends State<UpdateNotice> {
  /// 按了「重新启动」、就地問一句的時候。
  var _asking = false;
  var _busy = false;
  String? _error;

  String? get _lifecycleKey => serviceLifecycleStorageKeyForApi(
    widget.feed.api,
    backendId: widget.feed.backendId,
    webAppOverride: widget.webAppOverride,
    pageUriOverride: widget.pageUriOverride,
  );

  bool get _lifecycleLocked {
    final prefs = widget.prefs;
    final key = _lifecycleKey;
    if (prefs == null || key == null) return false;
    final record = ServiceLifecycleRecord.fromJson(prefs.serviceLifecycleRecord(key));
    if (record == null) return false;
    if (record.recoveredAt(widget.bootedAt)) return false;
    return record.outcome == LifecycleSubmitOutcome.accepted || prefs.hasTransientLifecycleLock(key);
  }

  /// 偵測到執行內核重開（bootedAt 改變）時，自動清除本機舊停止／卸載紀錄，不必打開設定頁才解鎖。
  void _pruneRecoveredLifecycle() {
    final prefs = widget.prefs;
    final key = _lifecycleKey;
    if (prefs == null || key == null) return;
    final record = ServiceLifecycleRecord.fromJson(prefs.serviceLifecycleRecord(key));
    if (record != null && record.recoveredAt(widget.bootedAt)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final current = ServiceLifecycleRecord.fromJson(prefs.serviceLifecycleRecord(key));
        if (current != null && current.recoveredAt(widget.bootedAt)) {
          prefs.setServiceLifecycleRecord(key, null);
        }
      });
    }
  }

  @override
  void initState() {
    super.initState();
    widget.feed.addListener(_changed);
    widget.prefs?.addListener(_changed);
    _pruneRecoveredLifecycle();
  }

  @override
  void didUpdateWidget(UpdateNotice old) {
    super.didUpdateWidget(old);
    if (!identical(old.feed, widget.feed)) {
      old.feed.removeListener(_changed);
      widget.feed.addListener(_changed);
    }
    if (!identical(old.prefs, widget.prefs)) {
      old.prefs?.removeListener(_changed);
      widget.prefs?.addListener(_changed);
    }
    if (old.bootedAt != widget.bootedAt || !identical(old.prefs, widget.prefs) || !identical(old.feed, widget.feed)) {
      _pruneRecoveredLifecycle();
    }
  }

  @override
  void dispose() {
    widget.feed.removeListener(_changed);
    widget.prefs?.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    _pruneRecoveredLifecycle();
    if (mounted) setState(() {});
  }

  /// 按下之後立刻寫「正在更新／正在下载」，不留可以再點一次的空檔；做成了先做 [then]（下載先寫成下載中），再重讀摘要。
  Future<void> _post(ServiceAction action, String failure, {VoidCallback? then}) async {
    if (_lifecycleLocked) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.feed.manager.perform(action);
      if (mounted) setState(() => _asking = false);
      then?.call();
    } catch (problem) {
      final message = problem is ApiError && problem.message.isNotEmpty ? problem.message : failure;
      if (mounted) setState(() => _error = message);
      rethrow;
    } finally {
      if (mounted) setState(() => _busy = false);
      unawaited(widget.feed.refresh());
    }
  }

  /// 換到下載好的那一版：做完之前一直寫「正在更新」；沒開始成就收起，照實寫。
  void _apply() {
    widget.feed.markApplying('apply');
    unawaited(_post(ServiceAction.apply, '没能开始更新').catchError((Object _) => widget.feed.cancelApplying()));
  }

  void _download(NoticeAvailable state) => unawaited(
    _post(
      ServiceAction.download,
      '没能开始下载',
      then: () => widget.feed.markDownloading(state.version, state.size),
    ).catchError((Object _) {}),
  );

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final error = _error;
    if (error != null) return _failed(c, error);
    final state = widget.feed.notice(widget.now);
    final channel = widget.feed.summary?.channel;
    switch (state) {
      case NoticeNone():
        return const SizedBox.shrink();
      case NoticeRunning(:final startedAt, :final rollback):
        return _Progress(
          text: rollback ? '正在回到上一版…' : '正在更新…',
          meta: duration(math.max(0, widget.now - startedAt)),
          onTap: widget.onOpen,
          trailingExtra: widget.trailingExtra,
        );
      case NoticeFailed(:final download):
        return _failed(c, download ? '新版本没有下载完成' : '上一次更新没有成功');
      case NoticeDownloading(:final version, :final percent):
        return _Progress(
          text: '正在下载部署包 ${versionWithKind(version, channel: channel)}',
          meta: percent == null ? null : '$percent%',
          onTap: widget.onOpen,
          trailingExtra: widget.trailingExtra,
        );
      case NoticeReady(:final version, :final restart):
        // 還由旧版托管应用代管：更新前先遷移（問的那一句寫遷移，見 confirmText）；一定重啟。
        final migrate = widget.feed.summary?.migrate ?? false;
        final locked = _lifecycleLocked;
        if (_asking && !locked) {
          final ending = widget.sessions.where((session) => session.running && session.restartEnds);
          return NoticeFrame(
            background: c.brandSoft,
            children: [
              Expanded(
                child: Text(confirmText(ending.length, migrate: migrate), style: _text(c.fg2)),
              ),
              NoticeButton(label: '取消', onPressed: _busy ? null : () => setState(() => _asking = false)),
              NoticeButton(label: _busy ? '正在开始…' : '重新启动', primary: true, onPressed: _busy ? null : _apply),
            ],
          );
        }
        return NoticeFrame(
          main: NoticeMain(
            icon: TapIcon.circleCheck,
            iconColor: locked ? c.mutedFg : c.brand,
            text: locked ? '已提交停止或卸载，暂停更新' : '${versionWithKind(version, channel: channel)} 已下载',
            color: locked ? c.mutedFg : c.fg,
            hint: '查看执行内核状态（设置 → 版本与更新）',
            onTap: widget.onOpen,
          ),
          children: [
            NoticeButton(
              label: restart || migrate ? '重新启动' : '应用',
              primary: true,
              onPressed: locked || _busy ? null : () => restart || migrate ? setState(() => _asking = true) : _apply(),
            ),
            ?widget.trailingExtra,
          ],
        );
      case NoticeAvailable(:final version, :final webOnly):
        final locked = _lifecycleLocked;
        final label = webOnly
            ? '网页客户端 ${versionWithKind(version, channel: channel)} 可更新'
            : '部署包 ${versionWithKind(version, channel: channel)} 可更新';
        return NoticeFrame(
          main: NoticeMain(
            icon: TapIcon.cloudDownload,
            iconColor: locked ? c.mutedFg : c.brand,
            text: locked ? '已提交停止或卸载，暂停更新' : label,
            color: locked ? c.mutedFg : c.fg,
            hint: '查看执行内核状态（设置 → 版本与更新）',
            onTap: widget.onOpen,
          ),
          children: [
            NoticeButton(
              label: _busy ? '正在开始…' : '下载',
              primary: true,
              onPressed: locked || _busy ? null : () => _download(state),
            ),
            ?widget.trailingExtra,
          ],
        );
    }
  }

  /// 沒成功（`.update-notice.is-failed`）：紅色的圖示與字，「查看」打開「关于与更新」。
  Widget _failed(TapColors c, String text) => Semantics(
    container: true,
    liveRegion: true,
    child: NoticeFrame(
      children: [
        TapIconView(TapIcon.circleAlert, size: 14 * _pxOf(context), color: c.destructive),
        Expanded(child: Text(text, style: _text(c.destructive))),
        // 自己一個節點：不然名稱併進整行的說明。
        Semantics(
          container: true,
          child: TapTextButton(
            label: '查看',
            onPressed: () {
              setState(() => _error = null);
              widget.onOpen();
            },
          ),
        ),
        ?widget.trailingExtra,
      ],
    ),
  );
}

/// 對話解析有未識別的紀錄時那一行（`.update-notice.is-parser`）：圖示用提醒色，字照常。
class ParserNotice extends StatefulWidget {
  const ParserNotice({super.key, required this.feed, required this.onOpen, this.prefs, this.trailingExtra});

  final ParserFeed feed;

  /// 打開設定的「对话解析」裡的這個 CLI。
  final ValueChanged<String> onOpen;

  /// 忽略過哪幾組記在這裡；沒給時只記在這一份裡（測試）。
  final Prefs? prefs;

  /// 單槽通知隊列附在最右側的切換角標。
  final Widget? trailingExtra;

  @override
  State<ParserNotice> createState() => _ParserNoticeState();
}

class _ParserNoticeState extends State<ParserNotice> {
  List<String> _dismissed = const [];

  List<String> get _ignored => widget.prefs?.parserDismissed ?? _dismissed;

  @override
  void initState() {
    super.initState();
    widget.feed.addListener(_changed);
  }

  @override
  void didUpdateWidget(ParserNotice old) {
    super.didUpdateWidget(old);
    if (identical(old.feed, widget.feed)) return;
    old.feed.removeListener(_changed);
    widget.feed.addListener(_changed);
  }

  @override
  void dispose() {
    widget.feed.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final notice = parserNotice(widget.feed.briefs, _ignored);
    if (notice == null) return const SizedBox.shrink();
    return NoticeFrame(
      main: NoticeMain(
        icon: TapIcon.circleAlert,
        iconColor: c.warning,
        text: '${agentNameOf(notice.agent)} 的记录中有 ${notice.count} 种未识别',
        color: c.fg2,
        hint: '查看未识别的记录（设置 → 对话解析）',
        onTap: () => widget.onOpen(notice.agent),
      ),
      children: [
        NoticeButton(
          label: '忽略',
          onPressed: () {
            final next = dismissParserNotice(_ignored, notice);
            final prefs = widget.prefs;
            if (prefs != null) prefs.parserDismissed = next;
            setState(() => _dismissed = next);
          },
        ),
        ?widget.trailingExtra,
      ],
    );
  }
}

/// 設定鍵（會話欄底部、電腦版收起那一排）：原生版的客户端有新版本時（[UpdateFeed.client]）右上角畫選單鈕上那一種小點
/// （[UpdateDot]），名稱多寫「客户端有新版本 vN」；打開設定，「客户端」那一類寫著新版本與「下载」。網頁版、沒給 [feed] 時
/// 不聽摘要，照原樣畫。小點離按鈕上緣、右緣各 5、8 見方（乘 [unit]），壓在齒輪圖示的右上角，跟收起那一排的未讀點同一個位置。
class SettingsUpdateHint extends StatelessWidget {
  const SettingsUpdateHint({super.key, required this.feed, required this.builder, this.unit = 1, this.ring});

  final UpdateFeed? feed;

  /// 畫設定鍵；參數是它的名稱（無障礙名稱）。
  final Widget Function(String label) builder;

  /// CSS 像素乘多少（電腦版是 desktopPx）。
  final double unit;

  /// 小點外面那一圈的顏色（後面的底色，見 [UpdateDot.ring]）。
  final Color? ring;

  @override
  Widget build(BuildContext context) {
    final feed = this.feed;
    if (nativeClientPlatform() != null) {
      final updater = DirectClientUpdater.instance;
      final selfUpdate = SelfUpdateController.instance..ensureSynced();
      return ListenableBuilder(
        listenable: Listenable.merge([updater, selfUpdate]),
        builder: (context, _) {
          // 有已下載核對完成的待繼續安裝包時優先提示「继续安装」；否則在有新版本時點亮。
          final pendingContinue = selfUpdate.hasPendingInstall;
          final release = updater.noticeRelease();
          final hint = pendingContinue ? '客户端更新可继续安装' : (release == null ? null : clientNewerText(release));
          // 有沒有小點都包同一層 Stack：小點出現時設定鍵不重建（滑過、鍵盤焦點照舊）。
          return Stack(
            clipBehavior: Clip.none,
            children: [
              builder(hint == null ? '设置' : '设置（$hint）'),
              if (hint != null)
                Positioned(
                  top: 5 * unit,
                  right: 5 * unit,
                  child: UpdateDot(unit: unit, ring: ring),
                ),
            ],
          );
        },
      );
    }
    if (isWebApp) {
      final webFeed = feed == null ? null : workspaceWebUpdateFeed(feed.api, backendId: feed.backendId);
      final listenable = webFeed == null ? ClientUpdate.instance : Listenable.merge([ClientUpdate.instance, webFeed]);
      return ListenableBuilder(
        listenable: listenable,
        builder: (context, _) {
          final hasWebUpdate = ClientUpdate.instance.ready || (webFeed?.hasUpdateNotice ?? false);
          return Stack(
            clipBehavior: Clip.none,
            children: [
              builder(hasWebUpdate ? '设置（网页客户端有新版本）' : '设置'),
              if (hasWebUpdate)
                Positioned(
                  top: 5 * unit,
                  right: 5 * unit,
                  child: UpdateDot(unit: unit, ring: ring),
                ),
            ],
          );
        },
      );
    }
    return builder('设置');
  }
}

/// 會話欄上的客戶端版本號（電腦在底部工具列最右邊，手機在頂端連線狀態旁邊）：只寫版本號，滑鼠停著時寫頻道與執行內核的
/// 版本；點擊打開設定的「版本与更新」。
class SidebarVersion extends StatefulWidget {
  const SidebarVersion({super.key, required this.info, required this.onTap});

  /// 目前根伺服器的資訊：執行內核的版本，與網頁版沒有編進版本時的替代值。
  final BackendInfo? info;
  final VoidCallback onTap;

  @override
  State<SidebarVersion> createState() => _SidebarVersionState();
}

class _SidebarVersionState extends State<SidebarVersion> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = _pxOf(context);
    final touch = UiScale.touchOf(context);
    final info = widget.info;
    final client = ownClientVersionText(info, web: isWebApp);
    final core = info?.version?.trim() ?? '';
    final chip = FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        button: true,
        label: '客户端版本 $client，查看版本与更新',
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              height: 26 * k,
              padding: EdgeInsets.symmetric(horizontal: 6 * k),
              decoration: BoxDecoration(
                color: _hover ? c.fg.withValues(alpha: 0.06) : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Center(
                widthFactor: 1,
                child: Text(
                  bareVersion(client),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(
                    10.6786,
                    height: 16,
                    color: _hover ? c.fg2 : c.mutedFg,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (touch) return TouchHitPad(minWidth: 40, minHeight: 40, child: chip);
    if (Overlay.maybeOf(context) == null) return chip;
    return TitleTip(
      message: [
        '客户端 $client',
        if (core.isNotEmpty) '执行内核 ${versionWithKind(core, channel: info?.compat.channel)}',
        '点击查看版本与更新',
      ].join('\n'),
      child: chip,
    );
  }
}

/// 部署了新版、這一頁還沒換（`.update-ready`，網頁端 Sidebar.tsx 的 UpdateReady）：一整行，上面一條接縫，至少 40 高、左右留 14；
/// 14 的 RefreshCw 與品牌色的「网页客户端可更新」，右邊淡色的「重新载入」；滑鼠移上去淡灰底。點了重新載入（回到前景時沒有正在做的
/// 事也會自己換，見 lib/state/client_update.dart）。
class ClientUpdateRow extends StatefulWidget {
  const ClientUpdateRow({super.key, required this.update, this.trailingExtra});

  final ClientUpdate update;
  final Widget? trailingExtra;

  @override
  State<ClientUpdateRow> createState() => _ClientUpdateRowState();
}

class _ClientUpdateRowState extends State<ClientUpdateRow> {
  var _over = false;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.update,
    builder: (context, _) {
      if (!widget.update.ready) return const SizedBox.shrink();
      final c = TapTheme.colorsOf(context);
      final px = _pxOf(context);
      final reload = widget.update.reload;
      // 字照 `.update-ready`：12.5×縮放，行高照整頁的 1.5。
      final style = TapText.sans(11.6071, height: 17.4107, color: c.brand);
      return FocusTap(
        onTap: reload,
        child: Semantics(
          container: true,
          button: true,
          label: '网页客户端可更新 重新载入',
          hint: '新版网页客户端已就绪，重新加载页面后即可使用（草稿将保留）',
          excludeSemantics: true,
          onTap: reload,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _over = true),
            onExit: (_) => setState(() => _over = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: reload,
              excludeFromSemantics: true,
              child: AnimatedContainer(
                duration: TapMotion.fast,
                constraints: BoxConstraints(minHeight: 40 * px),
                padding: EdgeInsets.symmetric(horizontal: 14 * px),
                decoration: BoxDecoration(
                  color: _over && !UiScale.touchOf(context) ? c.muted : c.muted.withValues(alpha: 0),
                  border: Border(
                    top: BorderSide(color: c.border, width: px),
                  ),
                ),
                child: Row(
                  spacing: 8 * px,
                  children: [
                    TapIconView(TapIcon.refreshCw, size: 14 * px, color: c.brand),
                    Expanded(
                      child: Text('网页客户端可更新', maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
                    ),
                    Text('重新载入', style: style.copyWith(color: c.mutedFg)),
                    ?widget.trailingExtra,
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// 在 iPhone、iPad 的 Safari 裡用網頁版時建議添加到主屏幕（`.update-notice.is-home`，網頁端 HomeScreenNotice.tsx）：品牌色的
/// SquarePlus 與「建议添加到主屏幕使用」，點這一行展開怎麼添加；「知道了」以後不再提示（記在這台裝置）。原生版、已經是主屏幕 App、
/// 其他 App 裡的瀏覽器與電腦都不出現。
class HomeScreenNotice extends StatefulWidget {
  const HomeScreenNotice({super.key, this.prefs, this.suggest, this.trailingExtra});

  /// 「知道了」記在這裡；沒給時只記在這一份裡（測試）。
  final Prefs? prefs;

  /// 該不該提示；沒給時照這個瀏覽器判斷（測試給定）。
  final bool? suggest;
  final Widget? trailingExtra;

  @override
  State<HomeScreenNotice> createState() => _HomeScreenNoticeState();
}

class _HomeScreenNoticeState extends State<HomeScreenNotice> {
  var _open = false;
  var _dismissed = false;

  bool get _suggest =>
      widget.suggest ??
      suggestHomeScreen(page.pageUserAgent, standalone: page.standalonePage, touchPoints: page.pageTouchPoints);

  @override
  Widget build(BuildContext context) {
    if (_dismissed || widget.prefs?.homeScreenDismissed == true || !_suggest) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final px = _pxOf(context);
    final touch = UiScale.touchOf(context);
    void toggle() => setState(() => _open = !_open);
    return NoticeFrame(
      main: FocusTap(
        onTap: toggle,
        child: Semantics(
          container: true,
          button: true,
          expanded: _open,
          label: _open ? '建议添加到主屏幕使用 $homeScreenReason$homeScreenSteps' : '建议添加到主屏幕使用',
          excludeSemantics: true,
          onTap: toggle,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: toggle,
            excludeFromSemantics: true,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 36 : 32 * px),
              padding: EdgeInsets.only(left: 14 * px),
              child: Row(
                spacing: 8 * px,
                // 展開時圖示貼著第一行（`align-self: flex-start`，往下 2）。
                crossAxisAlignment: _open ? CrossAxisAlignment.start : CrossAxisAlignment.center,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: _open ? 2 * px : 0),
                    child: TapIconView(TapIcon.squarePlus, size: 14 * px, color: c.brand),
                  ),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('建议添加到主屏幕使用', style: _text(c.fg2)),
                        if (_open)
                          Padding(
                            padding: EdgeInsets.only(top: 4 * px),
                            // `small`：12×縮放、行高 1.5、淡色。
                            child: Text(
                              '$homeScreenReason$homeScreenSteps',
                              style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      children: [
        NoticeButton(
          label: '知道了',
          onPressed: () {
            widget.prefs?.homeScreenDismissed = true;
            setState(() => _dismissed = true);
          },
        ),
        ?widget.trailingExtra,
      ],
    );
  }
}

/// 一行提示的外框（`.update-notice`）：單槽收斂 ≤42px，上面一條接縫，左右留 12、10，裡面隔 8、上下置中。
class NoticeFrame extends StatelessWidget {
  const NoticeFrame({super.key, this.main, required this.children, this.background});

  final Widget? main;
  final List<Widget> children;
  final Color? background;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _pxOf(context);
    final touch = UiScale.touchOf(context);
    return Container(
      constraints: BoxConstraints(minHeight: touch ? 40 : 38 * px),
      padding: EdgeInsets.fromLTRB(main != null ? 0 : 12 * px, 3 * px, 10 * px, 3 * px),
      decoration: BoxDecoration(
        color: background,
        border: Border(
          top: BorderSide(color: c.border, width: px),
        ),
      ),
      child: Row(
        spacing: 6 * px,
        children: [
          if (main case final main?) Expanded(child: main),
          ...children,
        ],
      ),
    );
  }
}

/// 左邊可以點的那一塊（`.update-notice-main`）：圖示 14 加字，觸控至少 36 高（滑鼠 32），左邊留 14；滑鼠移上去時字加底線。
class NoticeMain extends StatefulWidget {
  const NoticeMain({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.text,
    required this.color,
    required this.onTap,
    this.hint,
  });

  final TapIcon icon;
  final Color iconColor;
  final String text;
  final Color color;
  final VoidCallback onTap;

  /// 網頁端滑鼠停著時的提示（`title`）：App 放在無障礙說明裡。
  final String? hint;

  @override
  State<NoticeMain> createState() => _NoticeMainState();
}

class _NoticeMainState extends State<NoticeMain> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final px = _pxOf(context);
    final touch = UiScale.touchOf(context);
    final style = _text(widget.color);
    return FocusTap(
      onTap: widget.onTap,
      child: Semantics(
        container: true,
        button: true,
        label: widget.text,
        hint: widget.hint,
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            excludeFromSemantics: true,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 36 : 32 * px),
              padding: EdgeInsets.only(left: 14 * px),
              child: Row(
                spacing: 8 * px,
                children: [
                  TapIconView(widget.icon, size: 14 * px, color: widget.iconColor),
                  Expanded(
                    child: Text(
                      widget.text,
                      style: _over && !touch
                          ? style.copyWith(decoration: TextDecoration.underline, decorationColor: widget.color)
                          : style,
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

/// 進度（`.update-notice.is-running`）：整行是一顆按鈕，打開「关于与更新」；轉圈、字、右邊淡色的百分比或用時；滑鼠移上去
/// 淡灰底。
class _Progress extends StatefulWidget {
  const _Progress({required this.text, required this.meta, required this.onTap, this.trailingExtra});

  final String text;
  final String? meta;
  final VoidCallback onTap;
  final Widget? trailingExtra;

  @override
  State<_Progress> createState() => _ProgressState();
}

class _ProgressState extends State<_Progress> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _pxOf(context);
    final meta = widget.meta;
    return FocusTap(
      onTap: widget.onTap,
      child: Semantics(
        container: true,
        button: true,
        label: meta == null ? widget.text : '${widget.text} $meta',
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            excludeFromSemantics: true,
            child: NoticeFrame(
              background: _over && !UiScale.touchOf(context) ? c.muted : null,
              children: [
                Spinner(size: 14 * px, color: c.fg2),
                Expanded(child: Text(widget.text, style: _text(c.fg2))),
                if (meta != null)
                  Text(
                    meta,
                    style: TapText.sans(
                      11.6071,
                      height: 17.4107,
                      color: c.mutedFg,
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                ?widget.trailingExtra,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 一行提示右邊的小按鈕：採中性描邊樣式（不再用實心橘磚與主操作或活躍會話爭奪視覺重心）。
class NoticeButton extends StatelessWidget {
  const NoticeButton({super.key, required this.label, required this.onPressed, this.primary = false});

  final String label;
  final VoidCallback? onPressed;

  /// 語義上代表主要確認動作，視覺仍維持中性描邊不搶重心。
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final touch = UiScale.touchOf(context);
    final button = TapButton(label: label, small: true, height: touch ? 30 : 26 * desktopPx, onPressed: onPressed);
    // 自己一個節點：不然名稱併進外層。
    return Semantics(container: true, child: button);
  }
}

/// 部分相容（執行內核版本偏舊，部分新功能不可用）時的安靜單行提示：可打開執行內核頁查看或暫時忽略。
class _CompatNoticeRow extends StatelessWidget {
  const _CompatNoticeRow({required this.compat, required this.onOpen, required this.onDismiss, this.trailingExtra});

  final CompatAssessment compat;
  final VoidCallback onOpen;
  final VoidCallback onDismiss;
  final Widget? trailingExtra;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _pxOf(context);
    return NoticeFrame(
      children: [
        TapIconView(TapIcon.info, size: 14 * px, color: c.mutedFg),
        Expanded(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onOpen,
            child: Text('执行内核版本偏旧，部分功能不可用', maxLines: 1, overflow: TextOverflow.ellipsis, style: _text(c.fg2)),
          ),
        ),
        NoticeButton(label: '查看', onPressed: onOpen),
        NoticeButton(label: '忽略', onPressed: onDismiss),
        ?trailingExtra,
      ],
    );
  }
}
