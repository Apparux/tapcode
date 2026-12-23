// 「版本与更新」頁首的「全部更新」卡片與確認頁（電腦頁首原地展開確認，手機自右側推入確認頁）。
// 使用每台伺服器共用的應用級 `UpdateAllController`（與 `UpdateFeed` 同生命週期，離開設定頁不釋放），
// 後端不支援時完全不呈現，確保原本分步更新介面維持原狀。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';

import '../../api/events.dart' show Link;
import '../../logic/update.dart';
import '../../logic/update_all.dart';
import '../../state/client_update.dart';
import '../../state/direct_client_updater.dart';
import '../../state/notice_feeds.dart' show UpdateFeed, ownClientBuild, ownClientVersion;
import '../../state/self_update.dart';
import '../../state/update_all_controller.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import '../../ui/page_sheet.dart';
import '../../ui/ui_scale.dart' show UiScale;
import 'parts.dart';
import 'settings.dart';

/// 依執行平台判斷「全部更新」所對應的用戶端類型。
UpdateAllClientKind updateAllClientKindOf({required bool web}) {
  if (web) return UpdateAllClientKind.web;
  return switch (defaultTargetPlatform) {
    TargetPlatform.macOS || TargetPlatform.windows => UpdateAllClientKind.desktopSelfUpdate,
    TargetPlatform.android => UpdateAllClientKind.android,
    TargetPlatform.iOS => UpdateAllClientKind.ios,
    _ => UpdateAllClientKind.other,
  };
}

/// 頁首「全部更新」自動接線區段（由 `UpdatePage` 掛在分頁欄上方）。
class UpdateAllHeaderSection extends StatefulWidget {
  const UpdateAllHeaderSection({
    super.key,
    required this.feed,
    required this.web,
    required this.serverName,
    required this.isOtherTarget,
    this.confirmTriggerSeq = 0,
    this.onOpenClientTab,
    this.onOpenCoreTab,
    this.selfUpdate,
  });

  final UpdateFeed feed;
  final bool web;
  final String serverName;
  final bool isOtherTarget;

  /// 由側欄「全部更新」按鈕帶入：遞增時自動打開確認卡／推入確認頁。
  final int confirmTriggerSeq;
  final VoidCallback? onOpenClientTab;
  final VoidCallback? onOpenCoreTab;
  final SelfUpdateController? selfUpdate;

  @override
  State<UpdateAllHeaderSection> createState() => _UpdateAllHeaderSectionState();
}

class _UpdateAllHeaderSectionState extends State<UpdateAllHeaderSection> {
  UpdateAllController? _ctrl;
  Timer? _tickTimer;

  UpdateAllController _ensureBound(SettingsController settings) {
    final server = settings.local.server;
    final key = '${server.connectAddress}|${server.id}';
    final kind = updateAllClientKindOf(web: widget.web);
    final ctrl = updateAllControllerOf(
      settings.localApi,
      backendKey: key,
      prefs: settings.prefs,
      clientKind: kind,
      ownClientVersion: ownClientVersion,
      ownClientBuild: ownClientBuild,
      refreshSummary: widget.feed.refresh,
      clientUpdate: ClientUpdate.instance,
      selfUpdate: widget.selfUpdate ?? SelfUpdateController.instance,
      resolveDesktopDownload: (target) => DirectClientUpdater.instance.resolveDownload(target),
      isBusy: () => ClientUpdate.instance.busy,
    );
    if (_ctrl != null && !identical(_ctrl, ctrl)) {
      _ctrl!.releaseSources(this);
    }
    ctrl.openIosUpdateSection = widget.onOpenClientTab;
    ctrl.bindSources(
      holder: this,
      feed: widget.feed,
      connection: settings.workspace,
      isConnected: () => settings.local.link == Link.online,
      readInfo: () => settings.localInfo,
      updater: DirectClientUpdater.instance,
      web: widget.web,
      syncImmediately: false,
    );
    _ctrl = ctrl;
    return ctrl;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ensureBound(SettingsScope.of(context));
  }

  @override
  void didUpdateWidget(UpdateAllHeaderSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.feed != widget.feed || oldWidget.web != widget.web) {
      _ensureBound(SettingsScope.read(context));
    } else {
      _ctrl?.openIosUpdateSection = widget.onOpenClientTab;
    }
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    // 控制器跟著 App 存活，離開設定頁時不釋放實例，僅釋放本頁對來源的持有權與 iOS 跳轉回呼。
    _ctrl?.releaseSources(this);
    if (_ctrl?.openIosUpdateSection == widget.onOpenClientTab) {
      _ctrl?.openIosUpdateSection = null;
    }
    super.dispose();
  }

  void _syncTickTimer(bool active) {
    if (active && _tickTimer == null) {
      _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!active && _tickTimer != null) {
      _tickTimer?.cancel();
      _tickTimer = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = SettingsScope.of(context);
    final ctrl = _ctrl ?? _ensureBound(settings);
    final updater = DirectClientUpdater.instance;

    return ListenableBuilder(
      listenable: Listenable.merge([widget.feed, ctrl, updater, settings.workspace, settings.prefs]),
      builder: (context, _) {
        final info = settings.localInfo;
        final summary = widget.feed.summary;
        final all = summary?.all;
        final connected = settings.local.link == Link.online;
        final nowMs = clock.now().millisecondsSinceEpoch;

        final nativeClients = resolveNativeClientsForUpdateAll(
          web: widget.web,
          info: info,
          plan: all?.plan,
          coreLatest: summary?.latest,
          ownBuild: ownClientBuild,
          updater: updater,
        );

        final view = ctrl.buildView(
          info: info,
          summary: all,
          connected: connected,
          nowMs: nowMs,
          clientForPlan: nativeClients.planned,
          isViewingOtherTarget: widget.isOtherTarget || settings.viewingRelay,
        );

        _syncTickTimer(view.phase == UpdateAllDisplayPhase.running && view.reconnecting);

        if (!view.visible) return const SizedBox.shrink();

        return Padding(
          padding: EdgeInsets.only(bottom: 14 * cssPx(context)),
          child: UpdateAllHeaderCard(
            view: view,
            serverName: widget.serverName.isEmpty ? '本机' : widget.serverName,
            clientKind: ctrl.clientKind,
            ownClientVersion: ownClientVersion,
            submitting: ctrl.submitting,
            cancelling: ctrl.cancelling,
            checkingConfirm: ctrl.checkingConfirm,
            actionError: ctrl.actionError,
            reconfirmPlan: ctrl.reconfirmPlan,
            confirmTriggerSeq: widget.confirmTriggerSeq,
            confirmListenable: Listenable.merge([widget.feed, ctrl, updater, settings.workspace]),
            readConfirmSnapshot: () {
              final curSummary = widget.feed.summary;
              final curAll = curSummary?.all;
              final curNative = resolveNativeClientsForUpdateAll(
                web: widget.web,
                info: settings.localInfo,
                plan: ctrl.reconfirmPlan ?? curAll?.plan,
                coreLatest: curSummary?.latest,
                ownBuild: ownClientBuild,
                updater: updater,
              );
              return UpdateAllConfirmSnapshot(
                plan: ctrl.reconfirmPlan ?? curAll?.plan,
                clientForPlan: curNative.planned,
                submitting: ctrl.submitting,
                checking: ctrl.checkingConfirm,
                actionError: ctrl.actionError,
              );
            },
            onPrepareConfirm: ctrl.prepareConfirm,
            onClearError: ctrl.clearActionError,
            onStart: (confirmed) async {
              final curSummary = widget.feed.summary;
              final curPlan = ctrl.reconfirmPlan ?? curSummary?.all?.plan;
              final curNative = resolveNativeClientsForUpdateAll(
                web: widget.web,
                info: settings.localInfo,
                plan: curPlan,
                coreLatest: curSummary?.latest,
                ownBuild: ownClientBuild,
                updater: updater,
              );
              if ((curPlan == null || !curPlan.hasAny) && curNative.planned != null) {
                await ctrl.startClientOnly(curNative.planned!);
                return true;
              }
              if (curPlan == null || !curPlan.hasAny) return false;
              final outcome = await ctrl.start(confirmed: confirmed, plannedNativeClient: curNative.planned);
              return outcome is UpdateAllStarted;
            },
            onCancelRun: view.run == null ? null : () => unawaited(ctrl.cancel(view.run!.id)),
            onRetryConnection: () => unawaited(widget.feed.refresh()),
            onReloadPage: ctrl.confirmManualReload,
            onOpenClientTab: widget.onOpenClientTab,
            onOpenCoreTab: widget.onOpenCoreTab,
            onDismiss: () => ctrl.dismissResult(view.run?.id),
          ),
        );
      },
    );
  }
}

/// 確認頁（尤其手機右側推入頁）透過 `ListenableBuilder` 即時讀取的最新快照。
class UpdateAllConfirmSnapshot {
  const UpdateAllConfirmSnapshot({
    required this.plan,
    this.clientForPlan,
    this.submitting = false,
    this.checking = false,
    this.actionError,
  });

  final UpdateAllPlan? plan;
  final ClientRelease? clientForPlan;
  final bool submitting;
  final bool checking;
  final String? actionError;
}

/// 頁首「全部更新」卡片（純呈現與互動，便於元件測試與截圖）。
class UpdateAllHeaderCard extends StatefulWidget {
  const UpdateAllHeaderCard({
    super.key,
    required this.view,
    required this.serverName,
    required this.clientKind,
    this.ownClientVersion = '',
    this.submitting = false,
    this.cancelling = false,
    this.checkingConfirm = false,
    this.actionError,
    this.reconfirmPlan,
    this.initialConfirming = false,
    this.confirmTriggerSeq = 0,
    this.confirmListenable,
    this.readConfirmSnapshot,
    this.onPrepareConfirm,
    this.onClearError,
    this.onStart,
    this.onCancelRun,
    this.onRetryConnection,
    this.onReloadPage,
    this.onOpenClientTab,
    this.onOpenCoreTab,
    this.onDismiss,
  });

  final UpdateAllViewState view;
  final String serverName;
  final UpdateAllClientKind clientKind;
  final String ownClientVersion;
  final bool submitting;
  final bool cancelling;
  final bool checkingConfirm;
  final String? actionError;
  final UpdateAllPlan? reconfirmPlan;

  /// 測試與截圖用：首幀即展開確認卡（電腦版）。
  final bool initialConfirming;

  /// 遞增時自動打開確認介面（供側欄「全部更新」按鈕直達確認）。
  final int confirmTriggerSeq;

  /// 供推入的手機確認頁監聽的即時狀態來源（確保確認頁內容隨檢查、提交與 409 重建）。
  final Listenable? confirmListenable;
  final UpdateAllConfirmSnapshot Function()? readConfirmSnapshot;

  final Future<void> Function()? onPrepareConfirm;
  final VoidCallback? onClearError;
  final Future<bool> Function(UpdateAllConfirmed confirmed)? onStart;
  final VoidCallback? onCancelRun;
  final VoidCallback? onRetryConnection;
  final VoidCallback? onReloadPage;
  final VoidCallback? onOpenClientTab;
  final VoidCallback? onOpenCoreTab;
  final VoidCallback? onDismiss;

  @override
  State<UpdateAllHeaderCard> createState() => _UpdateAllHeaderCardState();
}

class _UpdateAllHeaderCardState extends State<UpdateAllHeaderCard> {
  late var _confirming = widget.initialConfirming;
  var _handledConfirmSeq = 0;

  @override
  void initState() {
    super.initState();
    _maybeScheduleAutoConfirm();
  }

  @override
  void didUpdateWidget(UpdateAllHeaderCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.view.phase == UpdateAllDisplayPhase.running) {
      _confirming = false;
    }
    _maybeScheduleAutoConfirm();
  }

  void _maybeScheduleAutoConfirm() {
    if (widget.confirmTriggerSeq <= _handledConfirmSeq) return;
    _handledConfirmSeq = widget.confirmTriggerSeq;
    if (widget.view.phase != UpdateAllDisplayPhase.available && !widget.view.canRetry) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_openConfirm(context));
    });
  }

  UpdateAllConfirmSnapshot _currentConfirmSnapshot() =>
      widget.readConfirmSnapshot?.call() ??
      UpdateAllConfirmSnapshot(
        plan: widget.reconfirmPlan ?? widget.view.plan,
        clientForPlan: widget.view.clientForPlan,
        submitting: widget.submitting,
        checking: widget.checkingConfirm,
        actionError: widget.actionError,
      );

  Future<void> _openConfirm(BuildContext context) async {
    final touch = UiScale.touchOf(context);
    if (!touch) {
      await widget.onPrepareConfirm?.call();
      if (!mounted) return;
      final snap = _currentConfirmSnapshot();
      // 計畫與可更新用戶端皆為空時不進確認（已是最新）。
      if ((snap.plan == null || !snap.plan!.hasAny) && snap.clientForPlan == null) return;
      setState(() => _confirming = true);
      return;
    }

    // 手機先從右側推入確認頁並於頁內即時監聽，確保檢查更新、提交中與 409 重確認都會立即反映。
    unawaited(widget.onPrepareConfirm?.call());
    await showPageSheet<void>(
      context,
      title: '全部更新',
      back: '版本与更新',
      builder: (pageCtx) => UpdateAllConfirmPage(
        serverName: widget.serverName,
        clientKind: widget.clientKind,
        ownClientVersion: widget.ownClientVersion,
        listenable: widget.confirmListenable,
        readSnapshot: _currentConfirmSnapshot,
        onCancel: () {
          widget.onClearError?.call();
          if (pageCtx.mounted) Navigator.of(pageCtx).pop();
        },
        onConfirm: (confirmed) async {
          final ok = await widget.onStart?.call(confirmed) ?? false;
          if (ok && pageCtx.mounted) Navigator.of(pageCtx).pop();
          return ok;
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final view = widget.view;
    if (!view.visible) return const SizedBox.shrink();

    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);

    if (_confirming && !touch) {
      final snap = _currentConfirmSnapshot();
      return Container(
        key: const ValueKey('update-all-confirm-card'),
        padding: EdgeInsets.all(14 * k),
        decoration: BoxDecoration(
          color: c.surface,
          border: Border.all(color: c.brand.withValues(alpha: 0.45), width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
        ),
        child: UpdateAllConfirmBody(
          serverName: widget.serverName,
          clientKind: widget.clientKind,
          ownClientVersion: widget.ownClientVersion,
          snapshot: snap,
          onCancel: () {
            widget.onClearError?.call();
            setState(() => _confirming = false);
          },
          onConfirm: (confirmed) async {
            final ok = await widget.onStart?.call(confirmed) ?? false;
            if (ok && mounted) setState(() => _confirming = false);
          },
        ),
      );
    }

    return Container(
      key: const ValueKey('update-all-header-card'),
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 14 * k),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(
          color: switch (view.phase) {
            UpdateAllDisplayPhase.partial || UpdateAllDisplayPhase.failed => c.destructive.withValues(alpha: 0.4),
            UpdateAllDisplayPhase.confirmationChanged => c.warning.withValues(alpha: 0.45),
            UpdateAllDisplayPhase.available ||
            UpdateAllDisplayPhase.running ||
            UpdateAllDisplayPhase.actionRequired => c.brand.withValues(alpha: 0.35),
            _ => c.border,
          },
          width: k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: switch (view.phase) {
        UpdateAllDisplayPhase.available => _buildAvailable(context, view, touch),
        UpdateAllDisplayPhase.running => _buildRunning(context, view),
        UpdateAllDisplayPhase.actionRequired => _buildActionRequired(context, view),
        UpdateAllDisplayPhase.partial ||
        UpdateAllDisplayPhase.failed ||
        UpdateAllDisplayPhase.expired ||
        UpdateAllDisplayPhase.confirmationChanged => _buildIssue(context, view),
        UpdateAllDisplayPhase.succeeded ||
        UpdateAllDisplayPhase.cancelled ||
        UpdateAllDisplayPhase.upToDate => _buildDone(context, view),
        UpdateAllDisplayPhase.hidden => const SizedBox.shrink(),
      },
    );
  }

  Widget _buildAvailable(BuildContext context, UpdateAllViewState view, bool touch) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    final infoCol = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6 * k,
      children: [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6 * k,
          runSpacing: 4 * k,
          children: [
            TapIconView(TapIcon.cloudDownload, size: 15 * k, color: c.brand),
            Text(
              view.headline,
              style: TapText.sans(13.2, height: 19, weight: FontWeight.w600, color: c.fg),
            ),
            MetricPill(text: widget.serverName, tone: MetricTone.neutral, compact: true),
          ],
        ),
        for (final item in view.items) _ItemSummaryLine(item: item),
        if (widget.actionError case final err? when err.isNotEmpty)
          Text(err, style: TapText.sans(11.6071, height: 17, color: c.destructive)),
      ],
    );

    final actionBtn = TapButton(
      key: const ValueKey('update-all-trigger-btn'),
      label: widget.checkingConfirm ? '正在检查…' : '全部更新',
      icon: TapIcon.cloudDownload,
      iconSize: 14,
      small: !touch,
      block: touch,
      primary: true,
      spin: widget.checkingConfirm,
      onPressed: widget.checkingConfirm ? null : () => unawaited(_openConfirm(context)),
    );

    if (touch) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [infoCol, actionBtn],
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      spacing: 12 * k,
      children: [
        Expanded(child: infoCol),
        actionBtn,
      ],
    );
  }

  Widget _buildRunning(BuildContext context, UpdateAllViewState view) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [
        Row(
          spacing: 8 * k,
          children: [
            Spinner(size: 15 * k, color: c.brand),
            Expanded(
              child: Text(
                view.headline,
                style: TapText.sans(13.2, height: 19, weight: FontWeight.w600, color: c.fg),
              ),
            ),
            if (view.readOnly) const MetricPill(text: '只读查看', tone: MetricTone.neutral, compact: true),
          ],
        ),
        if (view.reconnecting && view.detail != null)
          Container(
            key: const ValueKey('update-all-reconnect-banner'),
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
            decoration: BoxDecoration(
              color: view.showSlowReconnectHint ? c.warningSoft : c.brandSoft,
              border: Border.all(
                color: (view.showSlowReconnectHint ? c.warning : c.brand).withValues(alpha: 0.35),
                width: k,
              ),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6 * k,
              children: [
                Text(view.detail!, style: TapText.sans(11.6071, height: 17.0, color: c.fg)),
                if (view.showSlowReconnectHint)
                  Wrap(
                    spacing: 8 * k,
                    runSpacing: 6 * k,
                    children: [
                      TapButton(
                        key: const ValueKey('update-all-recheck-conn-btn'),
                        label: '重新检查连接',
                        icon: TapIcon.refreshCw,
                        iconSize: 13,
                        small: true,
                        onPressed: widget.onRetryConnection,
                      ),
                    ],
                  ),
              ],
            ),
          ),
        for (final item in view.items) _RunItemRow(item: item),
        if (widget.actionError case final err? when err.isNotEmpty)
          Text(err, style: TapText.sans(11.6071, height: 17, color: c.destructive)),
        if (view.canCancel)
          Wrap(
            spacing: 8 * k,
            runSpacing: 8 * k,
            children: [
              TapButton(
                key: const ValueKey('update-all-cancel-btn'),
                label: widget.cancelling ? '正在取消…' : '取消更新',
                small: true,
                spin: widget.cancelling,
                onPressed: widget.cancelling ? null : widget.onCancelRun,
              ),
            ],
          ),
      ],
    );
  }

  Widget _buildIssue(BuildContext context, UpdateAllViewState view) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final isConfirmChanged = view.phase == UpdateAllDisplayPhase.confirmationChanged;
    final toneColor = isConfirmChanged ? c.warning : c.destructive;
    final showTopDetail =
        view.detail != null &&
        view.detail!.isNotEmpty &&
        !view.items.any((item) => item.error?.trim() == view.detail!.trim());

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [
        Row(
          spacing: 8 * k,
          children: [
            TapIconView(TapIcon.circleAlert, size: 15 * k, color: toneColor),
            Expanded(
              child: Text(
                view.headline,
                style: TapText.sans(
                  13.2,
                  height: 19,
                  weight: FontWeight.w600,
                  color: isConfirmChanged ? c.fg : c.destructive,
                ),
              ),
            ),
          ],
        ),
        if (showTopDetail) Text(view.detail!, style: TapText.sans(11.6071, height: 17.5, color: c.fg2)),
        for (final item in view.items) _RunItemRow(item: item),
        if (view.followUpPhase == UpdateAllFollowUpPhase.incompatibleSkipped)
          Text('当前执行内核暂不兼容新版客户端，已跳过客户端更新。', style: TapText.sans(11.6071, height: 17.0, color: c.mutedFg)),
        Wrap(
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            if (view.canRetry)
              TapButton(
                key: const ValueKey('update-all-retry-btn'),
                label: isConfirmChanged ? '重新确认' : '重试',
                icon: TapIcon.refreshCw,
                iconSize: 13,
                small: true,
                primary: true,
                onPressed: () => unawaited(_openConfirm(context)),
              ),
            if (view.followUpPhase == UpdateAllFollowUpPhase.failed && widget.onOpenClientTab != null)
              TapButton(
                key: const ValueKey('update-all-android-client-btn'),
                label: '前往客户端分页',
                small: true,
                primary: !view.canRetry,
                onPressed: widget.onOpenClientTab,
              ),
            if (widget.onOpenCoreTab != null) TapButton(label: '查看执行内核', small: true, onPressed: widget.onOpenCoreTab),
            if (widget.onDismiss != null) TapButton(label: '关闭', small: true, onPressed: widget.onDismiss),
          ],
        ),
      ],
    );
  }

  Widget _buildActionRequired(BuildContext context, UpdateAllViewState view) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final showTopDetail =
        view.detail != null &&
        view.detail!.isNotEmpty &&
        view.detail != view.headline &&
        !view.items.any((item) => item.detail == view.detail);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [
        Row(
          spacing: 8 * k,
          children: [
            TapIconView(TapIcon.circleAlert, size: 15 * k, color: c.warning),
            Expanded(
              child: Text(
                view.headline,
                style: TapText.sans(13.2, height: 19, weight: FontWeight.w600, color: c.fg),
              ),
            ),
          ],
        ),
        if (showTopDetail) Text(view.detail!, style: TapText.sans(11.6071, height: 17.5, color: c.fg2)),
        for (final item in view.items) _RunItemRow(item: item),
        Wrap(
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            if (widget.onOpenClientTab != null)
              TapButton(
                key: const ValueKey('update-all-android-client-btn'),
                label: '前往客户端分页',
                small: true,
                primary: true,
                onPressed: widget.onOpenClientTab,
              ),
            if (widget.onDismiss != null) TapButton(label: '关闭', small: true, onPressed: widget.onDismiss),
          ],
        ),
      ],
    );
  }

  Widget _buildDone(BuildContext context, UpdateAllViewState view) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    final showTopDetail =
        view.detail != null && view.detail!.isNotEmpty && !view.items.any((item) => item.detail == view.detail);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [
        Row(
          spacing: 8 * k,
          children: [
            TapIconView(TapIcon.circleCheck, size: 15 * k, color: c.success),
            Expanded(
              child: Text(
                view.headline,
                style: TapText.sans(13.2, height: 19, weight: FontWeight.w600, color: c.fg),
              ),
            ),
          ],
        ),
        if (showTopDetail) Text(view.detail!, style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg)),
        for (final item in view.items) _RunItemRow(item: item),
        Wrap(
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            if (view.followUpPhase == UpdateAllFollowUpPhase.promptReload)
              TapButton(
                key: const ValueKey('update-all-reload-btn'),
                label: '刷新页面',
                icon: TapIcon.refreshCw,
                iconSize: 13,
                small: true,
                primary: true,
                onPressed: widget.onReloadPage,
              ),
            if (view.followUpPhase == UpdateAllFollowUpPhase.openIos && widget.onOpenClientTab != null)
              TapButton(label: '前往 iOS 更新方式', small: true, primary: true, onPressed: widget.onOpenClientTab),
            if (view.followUpPhase == UpdateAllFollowUpPhase.manualAndroid && widget.onOpenClientTab != null)
              TapButton(
                key: const ValueKey('update-all-android-client-btn'),
                label: '前往客户端分页',
                small: true,
                primary: true,
                onPressed: widget.onOpenClientTab,
              ),
            if (widget.onDismiss != null) TapButton(label: '关闭', small: true, onPressed: widget.onDismiss),
          ],
        ),
      ],
    );
  }
}

/// 確認「全部更新」的核心內容（電腦頁首卡片內聯與手機右側推入頁共用）。
/// 一律依目前計畫（`snapshot.plan`）與本機可更新用戶端產生項目，不沿用上次失敗 `run` 裡已完成的舊項目。
class UpdateAllConfirmBody extends StatefulWidget {
  const UpdateAllConfirmBody({
    super.key,
    required this.serverName,
    required this.clientKind,
    this.ownClientVersion = '',
    required this.snapshot,
    required this.onCancel,
    required this.onConfirm,
  });

  final String serverName;
  final UpdateAllClientKind clientKind;
  final String ownClientVersion;
  final UpdateAllConfirmSnapshot snapshot;
  final VoidCallback onCancel;
  final Future<void> Function(UpdateAllConfirmed confirmed) onConfirm;

  @override
  State<UpdateAllConfirmBody> createState() => _UpdateAllConfirmBodyState();
}

class _UpdateAllConfirmBodyState extends State<UpdateAllConfirmBody> {
  var _armed = true;
  Timer? _armTimer;

  UpdateAllPlan? get _plan => widget.snapshot.plan;

  @override
  void initState() {
    super.initState();
    _resetArming();
  }

  @override
  void didUpdateWidget(UpdateAllConfirmBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.snapshot.plan?.unheldSessions != widget.snapshot.plan?.unheldSessions) {
      _resetArming();
    }
  }

  void _resetArming() {
    _armTimer?.cancel();
    final unheld = _plan?.unheldSessions ?? 0;
    if (unheld > 0) {
      _armed = false;
      _armTimer = Timer(const Duration(milliseconds: 600), () {
        if (mounted) setState(() => _armed = true);
      });
    } else {
      _armed = true;
    }
  }

  @override
  void dispose() {
    _armTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final snap = widget.snapshot;
    final plan = snap.plan;
    final items = buildUpdateAllConfirmItems(
      plan: plan,
      clientKind: widget.clientKind,
      ownClientVersion: widget.ownClientVersion,
      clientForPlan: snap.clientForPlan,
    );

    if (items.isEmpty) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              if (snap.checking)
                Spinner(size: 14 * k, color: c.brand)
              else
                TapIconView(TapIcon.circleCheck, size: 15 * k, color: c.success),
              Expanded(
                child: Text(
                  snap.checking ? '正在检查最新更新计划…' : '当前已是最新版本',
                  style: TapText.sans(13.2, height: 19, weight: FontWeight.w600, color: c.fg),
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 8 * k,
            children: [TapButton(label: '关闭', small: true, onPressed: widget.onCancel)],
          ),
        ],
      );
    }

    final restart = plan?.restart ?? false;
    final migrate = plan?.migrate ?? false;
    final unheld = plan?.unheldSessions ?? 0;
    final hasClient = snap.clientForPlan != null && widget.clientKind != UpdateAllClientKind.web;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6 * k,
          runSpacing: 4 * k,
          children: [
            Text(
              '确认更新当前服务器',
              style: TapText.sans(13.6, height: 20, weight: FontWeight.w600, color: c.fg),
            ),
            MetricPill(text: widget.serverName, tone: MetricTone.neutral, compact: true),
            if (snap.checking) Spinner(size: 13 * k, color: c.mutedFg),
          ],
        ),
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6 * k,
          children: [for (final item in items) _ItemSummaryLine(item: item, showSize: true)],
        ),
        if (plan != null)
          Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
            decoration: BoxDecoration(
              color: unheld > 0 ? c.warningSoft : c.muted.withValues(alpha: 0.45),
              border: Border.all(color: unheld > 0 ? c.warning.withValues(alpha: 0.4) : c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4 * k,
              children: [
                if (migrate) Text(migrateNote, style: TapText.sans(11.6071, height: 17.0, color: c.fg)),
                if (restart)
                  Text(
                    unheld > 0 ? '执行内核将重启，页面连接会中断几秒；$unheld 个会话将结束。' : '执行内核将重启，页面连接会中断几秒；正在执行的会话不会中断。',
                    style: TapText.sans(11.6071, height: 17.0, color: c.fg),
                  )
                else
                  Text('本次更新无需重启执行内核。', style: TapText.sans(11.6071, height: 17.0, color: c.fg2)),
                if (widget.clientKind == UpdateAllClientKind.web)
                  Text(
                    '更新完成后当前页面将自动刷新；若输入框有未发送内容或正在上传文件，将改为提示手动刷新。',
                    style: TapText.sans(11.6071, height: 17.0, color: c.fg2),
                  ),
                if (hasClient && widget.clientKind == UpdateAllClientKind.desktopSelfUpdate)
                  Text('执行内核更新完成后，客户端将自动重新启动并替换为新版本。', style: TapText.sans(11.6071, height: 17.0, color: c.fg)),
                if (hasClient && widget.clientKind == UpdateAllClientKind.android)
                  Text('执行内核更新完成后，可在客户端分页下载并安装新版安装包。', style: TapText.sans(11.6071, height: 17.0, color: c.fg2)),
                if (hasClient && widget.clientKind == UpdateAllClientKind.ios)
                  Text(
                    '执行内核更新完成后，将打开 iPhone 更新方式供订阅来源或下载安装包。',
                    style: TapText.sans(11.6071, height: 17.0, color: c.fg2),
                  ),
              ],
            ),
          ),
        if (snap.actionError case final err? when err.isNotEmpty)
          Text(err, style: TapText.sans(11.6071, height: 17.0, color: c.destructive)),
        Wrap(
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            TapButton(
              key: const ValueKey('update-all-confirm-cancel-btn'),
              label: '取消',
              small: true,
              onPressed: snap.submitting ? null : widget.onCancel,
            ),
            TapButton(
              key: const ValueKey('update-all-confirm-start-btn'),
              label: snap.submitting ? '正在启动…' : '开始更新',
              icon: TapIcon.cloudDownload,
              iconSize: 13,
              small: true,
              primary: true,
              spin: snap.submitting,
              onPressed: snap.submitting || !_armed
                  ? null
                  : () => unawaited(
                      widget.onConfirm(
                        plan?.toConfirmed() ??
                            const UpdateAllConfirmed(
                              restart: false,
                              unheldSessions: 0,
                              migrate: false,
                              channelSwitch: false,
                            ),
                      ),
                    ),
            ),
          ],
        ),
      ],
    );
  }
}

/// 手機端從右側推入的「确认全部更新」獨立頁面：內含 `ListenableBuilder` 即時追蹤控制器狀態變化。
class UpdateAllConfirmPage extends StatelessWidget {
  const UpdateAllConfirmPage({
    super.key,
    required this.serverName,
    required this.clientKind,
    this.ownClientVersion = '',
    this.listenable,
    required this.readSnapshot,
    required this.onCancel,
    required this.onConfirm,
  });

  final String serverName;
  final UpdateAllClientKind clientKind;
  final String ownClientVersion;
  final Listenable? listenable;
  final UpdateAllConfirmSnapshot Function() readSnapshot;
  final VoidCallback onCancel;
  final Future<bool> Function(UpdateAllConfirmed confirmed) onConfirm;

  Widget _content(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return SettingsScroll(
      child: Container(
        padding: EdgeInsets.all(14 * k),
        decoration: BoxDecoration(
          color: c.surface,
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
        ),
        child: UpdateAllConfirmBody(
          serverName: serverName,
          clientKind: clientKind,
          ownClientVersion: ownClientVersion,
          snapshot: readSnapshot(),
          onCancel: onCancel,
          onConfirm: (confirmed) async {
            await onConfirm(confirmed);
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final src = listenable;
    if (src == null) return _content(context);
    return ListenableBuilder(listenable: src, builder: (context, _) => _content(context));
  }
}

class _ItemSummaryLine extends StatelessWidget {
  const _ItemSummaryLine({required this.item, this.showSize = false});

  final UpdateAllDisplayItem item;
  final bool showSize;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final range = item.fromVersion.isNotEmpty ? '${item.fromVersion} → ${item.toVersion}' : item.toVersion;
    final sizePart = showSize && !item.bundled && item.size > 0 ? ' · ${formatSize(item.size)}' : '';
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 6 * k,
      runSpacing: 2 * k,
      children: [
        Text('$itemTitle$range$sizePart', style: TapText.sans(11.6071, height: 17.5, color: c.fg2)),
        if (item.channelSwitch) const MetricPill(text: '切换频道', tone: MetricTone.neutral, compact: true),
        if (item.detail case final detail? when detail.isNotEmpty)
          Text('· $detail', style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
      ],
    );
  }

  String get itemTitle => '${item.title} ';
}

class _RunItemRow extends StatelessWidget {
  const _RunItemRow({required this.item});

  final UpdateAllDisplayItem item;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    final (icon, color, statusText) = switch (item.state) {
      UpdateAllItemState.pending => (TapIcon.clock, c.mutedFg, '等待中'),
      UpdateAllItemState.downloading => (
        TapIcon.cloudDownload,
        c.brand,
        item.percent == null ? '正在下载…' : '下载中 ${item.percent}%',
      ),
      UpdateAllItemState.ready => (TapIcon.circleCheck, c.brand, '已就绪'),
      UpdateAllItemState.applying => (TapIcon.refreshCw, c.brand, '正在应用…'),
      UpdateAllItemState.succeeded => (TapIcon.circleCheck, c.success, '已完成'),
      UpdateAllItemState.failed => (TapIcon.circleAlert, c.destructive, '失败'),
      UpdateAllItemState.skipped => (TapIcon.info, c.mutedFg, '已跳过'),
    };

    final range = item.fromVersion.isNotEmpty && item.toVersion.isNotEmpty
        ? '${item.fromVersion} → ${item.toVersion}'
        : item.toVersion;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 3 * k,
      children: [
        Row(
          spacing: 8 * k,
          children: [
            TapIconView(icon, size: 14 * k, color: color),
            Expanded(
              child: Text(
                range.isEmpty ? item.title : '${item.title} · $range',
                style: TapText.sans(12.2, height: 18, weight: FontWeight.w500, color: c.fg),
              ),
            ),
            Text(
              statusText,
              style: TapText.sans(
                11.4,
                height: 17,
                color: color,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ],
        ),
        if (item.error case final err? when err.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(left: 22 * k),
            child: Text(err, style: TapText.sans(11.1429, height: 16.5, color: c.destructive)),
          )
        else if (item.detail case final detail? when detail.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(left: 22 * k),
            child: Text(detail, style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
          ),
      ],
    );
  }
}
