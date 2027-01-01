// 會話內的共享副本同步狀態膠囊、點擊浮層、A 端衝突輕提示條與「來源有新版本」提示。
// 僅當會話工作目錄屬於共享副本時呈現；普通本機項目會話完全不渲染本檔元件。
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart' show TextCapitalization, TextInputAction;
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/pool.dart';
import '../../platform/text_input.dart' show platformEnableSuggestions;
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner, TapButton, TapTextButton, TouchHitPad, mix;
import '../../ui/cursor_blink.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/status_popover.dart';
import '../../ui/ui_scale.dart';
import '../settings/pool_parts.dart' show PoolBranchBadge, formatPoolTime;
import 'inspector_parts.dart' show InspIconButton;

const _u = 13 / 14;
const _chipHeight = 26 * _u;
const _chipFont = 12 * _u;
const _chipLine = _chipFont * 1.5;

/// 狀態列分支膠囊旁的共享同步狀態膠囊（不依賴懸停，點擊展開浮層）。
class PoolSyncChip extends StatefulWidget {
  const PoolSyncChip({super.key, required this.sync, required this.open, required this.onTap});

  final PoolSessionSync sync;
  final bool open;
  final VoidCallback onTap;

  @override
  State<PoolSyncChip> createState() => _PoolSyncChipState();
}

class _PoolSyncChipState extends State<PoolSyncChip> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final sync = widget.sync;
    final text = mobile ? sync.mobileLabel : sync.desktopLabel;

    final Color textColor = switch (sync.kind) {
      PoolSessionSyncKind.conflict ||
      PoolSessionSyncKind.rebuilt ||
      PoolSessionSyncKind.sourcePaused ||
      PoolSessionSyncKind.unrelated => c.warning,
      PoolSessionSyncKind.syncing ||
      PoolSessionSyncKind.unpushed ||
      PoolSessionSyncKind.behind ||
      PoolSessionSyncKind.sourceSwitched => c.brand,
      PoolSessionSyncKind.rejected => c.destructive,
      PoolSessionSyncKind.synced || PoolSessionSyncKind.ready => c.fg2,
      PoolSessionSyncKind.unknown ||
      PoolSessionSyncKind.disconnected ||
      PoolSessionSyncKind.revoked ||
      PoolSessionSyncKind.paused ||
      PoolSessionSyncKind.unchecked => c.mutedFg,
    };

    Widget leading() {
      switch (sync.kind) {
        case PoolSessionSyncKind.synced:
          return Container(
            width: 6.5 * px,
            height: 6.5 * px,
            decoration: BoxDecoration(color: c.success, shape: BoxShape.circle),
          );
        case PoolSessionSyncKind.unpushed || PoolSessionSyncKind.behind:
          return Container(
            width: 6.5 * px,
            height: 6.5 * px,
            decoration: BoxDecoration(color: c.brand, shape: BoxShape.circle),
          );
        case PoolSessionSyncKind.ready:
          return Container(
            width: 6.5 * px,
            height: 6.5 * px,
            decoration: BoxDecoration(color: c.mutedFg, shape: BoxShape.circle),
          );
        case PoolSessionSyncKind.conflict || PoolSessionSyncKind.rebuilt:
          return Container(
            width: 6.5 * px,
            height: 6.5 * px,
            decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
          );
        case PoolSessionSyncKind.rejected:
          return Container(
            width: 6.5 * px,
            height: 6.5 * px,
            decoration: BoxDecoration(color: c.destructive, shape: BoxShape.circle),
          );
        case PoolSessionSyncKind.syncing:
          return Spinner(size: 11 * px, color: c.brand);
        case PoolSessionSyncKind.sourceSwitched:
          return TapIconView(TapIcon.gitBranch, size: 12 * px, color: textColor);
        case PoolSessionSyncKind.sourcePaused:
          return TapIconView(TapIcon.circleMinus, size: 12 * px, color: textColor);
        case PoolSessionSyncKind.unrelated:
          return TapIconView(TapIcon.triangleAlert, size: 12 * px, color: textColor);
        case PoolSessionSyncKind.unknown:
          return TapIconView(TapIcon.clock, size: 12 * px, color: textColor);
        case PoolSessionSyncKind.disconnected:
          return TapIconView(TapIcon.wifiOff, size: 12 * px, color: textColor);
        case PoolSessionSyncKind.revoked:
          return TapIconView(TapIcon.shieldOff, size: 12 * px, color: textColor);
        case PoolSessionSyncKind.paused:
          return TapIconView(TapIcon.circleMinus, size: 12 * px, color: textColor);
        case PoolSessionSyncKind.unchecked:
          return TapIconView(TapIcon.circleDashed, size: 12 * px, color: textColor);
      }
    }

    final bg = widget.open || _hover ? c.muted : const Color(0x00000000);
    final fg = widget.open ? c.fg : textColor;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: FocusTap(
        onTap: widget.onTap,
        radius: TapSizes.radiusPill,
        unit: px,
        child: Semantics(
          container: true,
          button: true,
          label: sync.semanticsLabel,
          excludeSemantics: true,
          onTap: widget.onTap,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              height: _chipHeight,
              padding: EdgeInsets.symmetric(horizontal: 7 * px),
              decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4 * px,
                children: [
                  leading(),
                  Text(
                    text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(_chipFont, height: _chipLine, weight: FontWeight.w500, color: fg),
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

enum _PoolPopoverView { overview, branches, confirm, conflict }

/// 一體式共享同步狀態浮層（沿用 StatusPopover.flush + PopUnifiedHeader + PopAction）。
/// 分為「本机文件夹／来源文件夹（只读）」與「远程副本／本地副本」兩段，讓使用者一眼對照兩端分支與改動狀態；
/// 在直連 A 且後端支援切換本機分支時，內嵌本機分支選擇、合併確認與 409 攔截引導。
class PoolSyncPopoverPanel extends StatefulWidget {
  const PoolSyncPopoverPanel({
    super.key,
    required this.replica,
    required this.sync,
    required this.rechecking,
    required this.refreshing,
    this.localOwner = false,
    this.localShare,
    this.localGit,
    this.localProjectPath,
    this.replicaServerName,
    this.hasLocalSession = false,
    this.onOpenLocalSession,
    this.onOpenLocalShareDetail,
    this.onLoadLocalBranches,
    this.onCheckoutLocalBranch,
    this.onCheckoutErrorWhenClosed,
    this.runningLocalSessionTitles = const [],
    this.feedback,
    this.error,
    required this.onRecheckPush,
    required this.onRefreshStatus,
    this.onOpenDetail,
    this.onUpdate,
    this.updating = false,
    this.onPush,
    this.pushing = false,
    this.pushOffline = false,
    this.onCancelQueued,
    this.onSwitchBranch,
    this.switching = false,
    this.onResolveLocalConflict,
  });

  final PoolReplica replica;
  final PoolSessionSync sync;
  final bool rechecking;
  final bool refreshing;
  final bool localOwner;

  /// A 端檢視遠端會話時的本機共享項目資訊（路徑、分支、暫停／衝突狀態）。
  final PoolShare? localShare;

  /// A 端檢視遠端會話時由 `GET /projects/{id}/git` 讀到的本機唯讀 Git 摘要；讀不到時為 null（不顯示假數字）。
  final PoolLocalGitSummary? localGit;

  /// A 端本機專案路徑的後備值（`localShare` 尚未載入時仍可顯示路徑）。
  final String? localProjectPath;

  /// A 端檢視遠端會話時，執行該會話的遠端伺服器名稱（顯示於「远程副本（名稱）」）。
  final String? replicaServerName;

  /// A 端該本機專案是否已有既有本機會話（決定按鈕顯示「在本机打开会话」或「在本机新建会话」）。
  final bool hasLocalSession;

  /// 開啟 A 端本機專案的既有會話或新建本機會話。
  final VoidCallback? onOpenLocalSession;

  /// 打開 A 端「设置 → 执行内核 → 共享文件夹」裡該共享的詳情頁。
  final VoidCallback? onOpenLocalShareDetail;

  /// 按下「切换本机分支」時才呼叫，讀取 `GET /pool/shares/{id}/git/branches`；為 null 時隱藏入口。
  final Future<PoolSourceBranches> Function()? onLoadLocalBranches;

  /// 執行 `POST /pool/shares/{id}/git/checkout`；與 [onLoadLocalBranches] 同時存在時才顯示入口。
  final Future<PoolSourceCheckoutResult> Function(String branch, {required bool confirm})? onCheckoutLocalBranch;

  /// 切換本機分支請求在浮層已關閉後才失敗時回呼，供會話頁以提示顯示後端訊息（浮層仍開啟時不呼叫，避免與攔截畫面重複）。
  final void Function(Object error)? onCheckoutErrorWhenClosed;

  /// A 端目前在此資料夾執行中的非 worktree 本機會話標題，與遠端未推送改動合併成單一確認卡。
  final List<String> runningLocalSessionTitles;

  final String? feedback;
  final String? error;
  final VoidCallback onRecheckPush;
  final VoidCallback onRefreshStatus;
  final VoidCallback? onOpenDetail;

  /// 來源有新版本、這個會話能一鍵更新時的「更新到最新」／「同步到远程」（見 [poolUpdateHintShown]）。
  final VoidCallback? onUpdate;
  final bool updating;

  /// 遠端工作區有未推送改動時的「推送并写回本机」／「推送本地改动」。
  final VoidCallback? onPush;
  final bool pushing;

  /// 連不上來源：推送會先記下，恢復連線後送出。
  final bool pushOffline;

  /// 取消已記下的推送，或關掉沒推成的原因。
  final VoidCallback? onCancelQueued;

  /// 來源切換分支或無共同歷史時的「切换到 <分支>」。
  final VoidCallback? onSwitchBranch;
  final bool switching;

  /// 主導端本機存在寫回衝突時一鍵直達「在本机处理冲突」。
  final VoidCallback? onResolveLocalConflict;

  @override
  State<PoolSyncPopoverPanel> createState() => _PoolSyncPopoverPanelState();
}

class _PoolSyncPopoverPanelState extends State<PoolSyncPopoverPanel> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  var _view = _PoolPopoverView.overview;
  var _branchLoadSeq = 0;
  var _loadingBranches = false;
  PoolSourceBranches? _branches;
  String? _branchesError;

  var _checkingOut = false;
  String? _pendingBranch;
  var _pendingConfirm = false;
  var _confirmUnpushed = false;
  List<String> _confirmSessions = const [];
  String? _confirmMessage;
  PoolSourceCheckoutConflict? _conflict;
  String? _checkoutError;

  bool get _canCheckoutLocal =>
      widget.localOwner && widget.onLoadLocalBranches != null && widget.onCheckoutLocalBranch != null;

  @override
  void initState() {
    super.initState();
    _search.addListener(() => setState(() {}));
    _searchFocus.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _openBranchPicker() {
    if (!_canCheckoutLocal || _checkingOut) return;
    _search.clear();
    setState(() {
      _view = _PoolPopoverView.branches;
      _conflict = null;
      _checkoutError = null;
      _confirmMessage = null;
    });
    _loadBranches();
  }

  void _loadBranches() {
    final loader = widget.onLoadLocalBranches;
    if (loader == null) return;
    final seq = ++_branchLoadSeq;
    setState(() {
      _loadingBranches = true;
      _branchesError = null;
      _branches = null;
    });
    loader().then(
      (result) {
        if (!mounted || seq != _branchLoadSeq) return;
        setState(() {
          _loadingBranches = false;
          _branches = result;
        });
      },
      onError: (Object err) {
        if (!mounted || seq != _branchLoadSeq) return;
        setState(() {
          _loadingBranches = false;
          _branchesError = err is ApiError ? err.message : '$err';
        });
      },
    );
  }

  void _selectBranch(String branch) {
    if (_checkingOut || branch.isEmpty) return;
    final hasUnpushed = widget.replica.local?.hasLocalChanges == true;
    final runningSessions = widget.runningLocalSessionTitles;
    if (hasUnpushed) {
      setState(() {
        _view = _PoolPopoverView.confirm;
        _pendingBranch = branch;
        _pendingConfirm = runningSessions.isNotEmpty;
        _confirmUnpushed = true;
        _confirmSessions = runningSessions;
        _confirmMessage = null;
        _conflict = null;
        _checkoutError = null;
      });
      return;
    }
    _runCheckout(branch, confirm: false);
  }

  Future<void> _runCheckout(String branch, {required bool confirm}) async {
    final checkout = widget.onCheckoutLocalBranch;
    if (checkout == null || _checkingOut) return;
    setState(() {
      _checkingOut = true;
      _pendingBranch = branch;
      _pendingConfirm = confirm;
      _conflict = null;
      _checkoutError = null;
    });
    try {
      await checkout(branch, confirm: confirm);
      if (!mounted) return;
      setState(() {
        _checkingOut = false;
        _view = _PoolPopoverView.overview;
        _conflict = null;
        _checkoutError = null;
        _confirmUnpushed = false;
        _confirmSessions = const [];
        _confirmMessage = null;
      });
    } catch (err) {
      if (!mounted) {
        widget.onCheckoutErrorWhenClosed?.call(err);
        return;
      }
      final conflict = PoolSourceCheckoutConflict.tryParse(err);
      if (conflict != null && conflict.code == 'sessions_running') {
        setState(() {
          _checkingOut = false;
          _view = _PoolPopoverView.confirm;
          _pendingBranch = branch;
          _pendingConfirm = true;
          _confirmUnpushed = false;
          _confirmMessage = conflict.message;
          _confirmSessions = [for (final s in conflict.sessions) s.title.trim().isNotEmpty ? s.title.trim() : '未命名会话'];
          _conflict = null;
          _checkoutError = null;
        });
        return;
      }
      setState(() {
        _checkingOut = false;
        _view = _PoolPopoverView.conflict;
        _conflict = conflict;
        _checkoutError = conflict == null ? (err is ApiError ? err.message : '$err') : null;
      });
    }
  }

  Widget _subHeader(TapColors c, double k, bool touch, {required String title, required VoidCallback onBack}) {
    final hPad = (touch ? 12 : 14) * k;
    return Padding(
      padding: EdgeInsets.fromLTRB(hPad - 4 * k, 8 * k, hPad, 8 * k),
      child: Row(
        spacing: 6 * k,
        children: [
          Semantics(
            button: true,
            label: '返回',
            excludeSemantics: true,
            onTap: _checkingOut ? null : onBack,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _checkingOut ? null : onBack,
              child: ConstrainedBox(
                constraints: BoxConstraints(minWidth: touch ? 36 : 26 * k, minHeight: touch ? 36 : 26 * k),
                child: Center(
                  child: TapIconView(
                    TapIcon.chevronLeft,
                    size: 15 * k,
                    color: _checkingOut ? c.mutedFg.withValues(alpha: 0.45) : c.fg2,
                  ),
                ),
              ),
            ),
          ),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(12.5357, height: 18.0, weight: FontWeight.w600, color: c.fg),
            ),
          ),
          if (_checkingOut) ...[
            Spinner(size: 12 * k, color: c.brand),
            Text('正在切换…', style: TapText.sans(11.1429, height: 16.0, color: c.mutedFg)),
          ],
        ],
      ),
    );
  }

  Widget _buildBranchesView(BuildContext context, TapColors c, double k, bool touch) {
    final hPad = (touch ? 12 : 14) * k;
    final words = _search.text.trim().toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    final all = _branches?.local ?? const <PoolSourceBranch>[];
    final shown = words.isEmpty
        ? all
        : [
            for (final b in all)
              if (words.every((w) => b.name.toLowerCase().contains(w))) b,
          ];
    final focused = _searchFocus.hasFocus;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _subHeader(c, k, touch, title: '切换本机分支', onBack: () => setState(() => _view = _PoolPopoverView.overview)),
        const PopDivider(),
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 8 * k, hPad, 6 * k),
          child: Semantics(
            label: '搜索本地分支',
            textField: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _searchFocus.requestFocus,
              child: AnimatedContainer(
                duration: TapMotion.fast,
                height: touch ? 36 : 30 * 13 / 14,
                padding: const EdgeInsets.symmetric(horizontal: 9),
                decoration: BoxDecoration(
                  color: c.bg,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.9),
                  border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border),
                  boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3)],
                ),
                child: Row(
                  children: [
                    TapIconView(TapIcon.search, size: 14, color: c.mutedFg),
                    const SizedBox(width: 6),
                    Expanded(
                      child: CupertinoTextField(
                        cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                        controller: _search,
                        focusNode: _searchFocus,
                        autofocus: !touch,
                        decoration: null,
                        padding: EdgeInsets.zero,
                        style: TapText.sans(12, height: 18, color: c.fg),
                        placeholder: '搜索本地分支',
                        placeholderStyle: TapText.sans(12, height: 18, color: c.mutedFg),
                        cursorColor: c.brand,
                        autocorrect: false,
                        enableSuggestions: platformEnableSuggestions(),
                        textCapitalization: TextCapitalization.none,
                        textInputAction: TextInputAction.search,
                      ),
                    ),
                    if (_search.text.isNotEmpty)
                      Semantics(
                        button: true,
                        label: '清除搜索',
                        excludeSemantics: true,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: _search.clear,
                          child: Padding(
                            padding: const EdgeInsets.only(left: 4),
                            child: TapIconView(TapIcon.x, size: 14, color: c.mutedFg),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_loadingBranches)
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 12 * k, hPad, 16 * k),
            child: Row(
              spacing: 8 * k,
              children: [
                Spinner(size: 13 * k, color: c.brand),
                Text('正在读取本地分支…', style: TapText.sans(11.6071, height: 17.0, color: c.mutedFg)),
              ],
            ),
          )
        else if (_branchesError != null)
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 8 * k, hPad, 12 * k),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 8 * k,
              children: [
                Text('无法读取本地分支：$_branchesError', style: TapText.sans(11.6071, height: 17.2, color: c.destructive)),
                TapButton(label: '重试', icon: TapIcon.refreshCw, small: true, onPressed: _loadBranches),
              ],
            ),
          )
        else if (shown.isEmpty)
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 10 * k, hPad, 14 * k),
            child: Text(
              words.isEmpty ? '暂无可切换的本地分支' : '未找到匹配的本地分支',
              style: TapText.sans(11.6071, height: 17.0, color: c.mutedFg),
            ),
          )
        else
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: touch ? 300 : 260 * k),
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(6 * k, 0, 6 * k, 8 * k),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final branch in shown)
                    _SourceBranchRow(
                      branch: branch,
                      busy: _checkingOut,
                      pending: _checkingOut && _pendingBranch == branch.name,
                      onTap: (branch.current || branch.inOtherWorktree || _checkingOut)
                          ? null
                          : () => _selectBranch(branch.name),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildConfirmView(BuildContext context, TapColors c, double k, bool touch) {
    final hPad = (touch ? 12 : 14) * k;
    final branch = _pendingBranch ?? '';
    final remoteName = (widget.replicaServerName?.trim().isNotEmpty == true) ? widget.replicaServerName!.trim() : '远程';
    final unpushedSummary = poolPushSummary(widget.replica.local) ?? '未推送的改动';
    final unpushedText = '远程副本（$remoteName）有未推送的改动（$unpushedSummary）。切换本机分支后，远程副本仍留在原分支，后续推送将被拒绝。';

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _subHeader(
          c,
          k,
          touch,
          title: '确认切换到 $branch',
          onBack: () => setState(() => _view = _PoolPopoverView.branches),
        ),
        const PopDivider(),
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 10 * k, hPad, 12 * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              if (_confirmUnpushed) Text(unpushedText, style: TapText.sans(11.6071, height: 17.5, color: c.fg)),
              if (_confirmMessage != null && _confirmMessage!.isNotEmpty)
                Text(_confirmMessage!, style: TapText.sans(11.6071, height: 17.5, color: c.fg))
              else if (_confirmSessions.isNotEmpty)
                Text(
                  '本机有 ${_confirmSessions.length} 个会话正在此文件夹运行，切换分支会立即改变它们看到的文件：',
                  style: TapText.sans(11.6071, height: 17.5, color: c.fg),
                ),
              if (_confirmSessions.isNotEmpty)
                Container(
                  width: double.infinity,
                  padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
                  decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 3 * k,
                    children: [
                      for (final title in _confirmSessions)
                        Text(
                          '· $title',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(11.1429, height: 16.5, color: c.fg2),
                        ),
                    ],
                  ),
                ),
              Wrap(
                spacing: 6 * k,
                runSpacing: 6 * k,
                children: [
                  if (_confirmUnpushed && widget.onPush != null)
                    TapButton(
                      label: '先推送并写回本机',
                      primary: true,
                      small: true,
                      block: touch,
                      onPressed: _checkingOut
                          ? null
                          : () {
                              setState(() => _view = _PoolPopoverView.overview);
                              widget.onPush?.call();
                            },
                    ),
                  TapButton(
                    label: _checkingOut ? '正在切换…' : '仍切换',
                    primary: !(_confirmUnpushed && widget.onPush != null),
                    small: true,
                    spin: _checkingOut,
                    block: touch,
                    onPressed: _checkingOut ? null : () => _runCheckout(branch, confirm: _pendingConfirm),
                  ),
                  TapButton(
                    label: '取消',
                    small: true,
                    block: touch,
                    onPressed: _checkingOut ? null : () => setState(() => _view = _PoolPopoverView.branches),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildConflictView(BuildContext context, TapColors c, double k, bool touch) {
    final hPad = (touch ? 12 : 14) * k;
    final conflict = _conflict;
    final branch = _pendingBranch ?? '';
    final message = conflict?.message ?? _checkoutError ?? '切换分支失败';
    final ignored = conflict != null && conflict.code == 'ignored_conflict'
        ? poolSourceCheckoutIgnoredSummary(conflict.files, conflict.count)
        : null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _subHeader(c, k, touch, title: '无法切换本机分支', onBack: () => setState(() => _view = _PoolPopoverView.branches)),
        const PopDivider(),
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 10 * k, hPad, 12 * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              Text(message, style: TapText.sans(11.6071, height: 17.5, color: c.destructive)),
              if (ignored != null && ignored.shown.isNotEmpty)
                Container(
                  width: double.infinity,
                  padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
                  decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 3 * k,
                    children: [
                      for (final file in ignored.shown)
                        Text(
                          file,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.mono(10.6786, height: 16.0, color: c.fg2),
                        ),
                      if (ignored.remaining > 0)
                        Text(
                          '其余 ${ignored.remaining} 个文件（共 ${ignored.total} 个）',
                          style: TapText.sans(10.6786, height: 16.0, color: c.mutedFg),
                        ),
                    ],
                  ),
                ),
              Wrap(
                spacing: 6 * k,
                runSpacing: 6 * k,
                children: [
                  if (conflict?.code == 'dirty' && widget.onOpenLocalSession != null)
                    TapButton(
                      label: widget.hasLocalSession ? '在本机打开会话' : '在本机新建会话',
                      primary: true,
                      small: true,
                      block: touch,
                      onPressed: widget.onOpenLocalSession,
                    ),
                  if (conflict?.code == 'blocked' && conflict!.waiting != null)
                    TapButton(
                      label: _checkingOut ? '正在切换…' : '切换回 ${conflict.waiting}',
                      primary: true,
                      small: true,
                      spin: _checkingOut,
                      block: touch,
                      onPressed: _checkingOut ? null : () => _selectBranch(conflict.waiting!),
                    )
                  else if (conflict?.code == 'blocked' && widget.onResolveLocalConflict != null)
                    TapButton(
                      label: '在本机处理冲突',
                      primary: true,
                      small: true,
                      block: touch,
                      onPressed: widget.onResolveLocalConflict,
                    ),
                  if ((conflict?.code == 'busy' || conflict == null) && branch.isNotEmpty)
                    TapButton(
                      label: _checkingOut ? '正在切换…' : '重试',
                      primary: true,
                      small: true,
                      spin: _checkingOut,
                      block: touch,
                      onPressed: _checkingOut ? null : () => _runCheckout(branch, confirm: _pendingConfirm),
                    ),
                  TapButton(
                    label: '返回',
                    small: true,
                    block: touch,
                    onPressed: _checkingOut ? null : () => setState(() => _view = _PoolPopoverView.overview),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final hPad = (touch ? 12 : 14) * k;

    if (_view == _PoolPopoverView.branches) return _buildBranchesView(context, c, k, touch);
    if (_view == _PoolPopoverView.confirm) return _buildConfirmView(context, c, k, touch);
    if (_view == _PoolPopoverView.conflict) return _buildConflictView(context, c, k, touch);

    final replica = widget.replica;
    final sync = widget.sync;
    final localOwner = widget.localOwner;
    final localShare = widget.localShare;
    final localGit = widget.localGit;
    final localProjectPath = widget.localProjectPath;
    final replicaServerName = widget.replicaServerName;
    final hasLocalSession = widget.hasLocalSession;
    final onOpenLocalSession = widget.onOpenLocalSession;
    final onOpenLocalShareDetail = widget.onOpenLocalShareDetail;
    final feedback = widget.feedback;
    final error = widget.error;
    final rechecking = widget.rechecking;
    final refreshing = widget.refreshing;
    final onRecheckPush = widget.onRecheckPush;
    final onRefreshStatus = widget.onRefreshStatus;
    final onOpenDetail = widget.onOpenDetail;
    final onUpdate = widget.onUpdate;
    final updating = widget.updating;
    final onPush = widget.onPush;
    final pushing = widget.pushing;
    final onSwitchBranch = widget.onSwitchBranch;
    final switching = widget.switching;
    final onResolveLocalConflict = widget.onResolveLocalConflict;

    final Color dotColor = switch (sync.kind) {
      PoolSessionSyncKind.synced => c.success,
      PoolSessionSyncKind.syncing ||
      PoolSessionSyncKind.unpushed ||
      PoolSessionSyncKind.behind ||
      PoolSessionSyncKind.sourceSwitched => c.brand,
      PoolSessionSyncKind.conflict ||
      PoolSessionSyncKind.rebuilt ||
      PoolSessionSyncKind.sourcePaused ||
      PoolSessionSyncKind.unrelated => c.warning,
      PoolSessionSyncKind.rejected => c.destructive,
      _ => c.mutedFg,
    };

    final latestPush = sync.latestPush;
    final commit = shortCommit(latestPush?.commit);
    final pushTime = latestPush != null && (latestPush.updatedAt > 0 || latestPush.createdAt > 0)
        ? formatPoolTime(latestPush.updatedAt > 0 ? latestPush.updatedAt : latestPush.createdAt)
        : null;
    final recheckLabel = commit.isNotEmpty ? '重新查询提交 $commit 的写回结果' : '重新查询写回结果';
    final sectionTitleStyle = TapText.sans(11.1429, height: 16.0, weight: FontWeight.w600, color: c.mutedFg);

    // 整理本機／來源段的狀態文字（讀不到或舊版後端缺欄位時直接省略，不寫假數字）。
    final localPath =
        (localShare?.path.trim().isNotEmpty == true ? localShare!.path.trim() : null) ??
        (localProjectPath?.trim().isNotEmpty == true ? localProjectPath!.trim() : null);
    final localBranch =
        localGit?.branch ??
        (localShare?.branch != null && localShare!.branch!.isNotEmpty ? localShare.branch : null) ??
        (replica.sourceBranch != null && replica.sourceBranch!.isNotEmpty ? replica.sourceBranch : null);
    final localDirtyText = poolLocalGitDirtyText(localGit);
    final localPaused = localShare?.isSourcePaused == true || (localOwner && sync.isSourcePaused);
    final localUnversioned = localGit != null
        ? !localGit.isRepo
        : (localShare != null ? localShare.isUnversioned : replica.isSourceUnversioned);
    final replicaBranch = (replica.branch != null && replica.branch!.isNotEmpty) ? replica.branch : null;
    final pushBranchNote = !localOwner || localPaused || localUnversioned || localBranch == null
        ? null
        : (replicaBranch != null && replicaBranch != localBranch)
        ? '本机当前在 $localBranch，与远程副本的 $replicaBranch 不同，推送会被拒绝'
        : (replica.local?.hasLocalChanges == true ? '推送将写回本机当前分支 $localBranch' : null);
    final localPauseState = localShare?.isSourcePaused == true ? localShare!.syncState : replica.sourceState;
    final localPauseLine = isPoolSyncPausedNoGit(localPauseState)
        ? '未找到原 Git 仓库（已暂停同步）'
        : isPoolSyncPausedDetachedOrRebase(localPauseState)
        ? '不在任何分支上（已暂停同步）'
        : '已暂停同步';
    final localOpText = switch (localGit?.operation?.kind) {
      'rebase' => '正在变基',
      'merge' => '正在合并',
      'cherry-pick' => '正在拣选提交',
      'revert' => '正在还原提交',
      'bisect' => '正在二分查找',
      final op? when op.isNotEmpty => op,
      _ => null,
    };

    final remoteHost = replicaServerName?.trim() ?? '';
    final remoteSectionTitle = localOwner ? (remoteHost.isNotEmpty ? '远程副本（$remoteHost）' : '远程副本') : '本地副本';
    final replicaSummary = poolPushSummary(replica.local);
    final sourceBranchLine = () {
      final parts = <String>[];
      if (sync.isSourcePaused) {
        parts.add(
          isPoolSyncPausedNoGit(replica.sourceState)
              ? '未找到原 Git 仓库（已暂停同步）'
              : replica.sourceState != null && !isPoolSyncPausedDetachedOrRebase(replica.sourceState)
              ? '已暂停同步'
              : '不在任何分支上（已暂停同步）',
        );
      } else if (replica.sourceBranch != null && replica.sourceBranch!.isNotEmpty) {
        parts.add('分支 ${replica.sourceBranch}${replica.isSourceUnversioned ? '（本地）' : ''}');
      }
      if (!sync.isSourcePaused && (replica.sourceChanged || replica.hasUpdate)) {
        parts.add('来源有新改动');
      }
      return parts.join(' · ');
    }();

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PopUnifiedHeader(title: localOwner ? '远程同步 · 本机项目' : '共享同步 · 来自 ${sync.serverName}', dotColor: dotColor),
        // 頂部總覽狀態（標題 + 說明）
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 10 * k, hPad, 8 * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 4 * k,
            children: [
              Row(
                spacing: 6 * k,
                children: [
                  if (sync.kind == PoolSessionSyncKind.syncing)
                    Spinner(size: 13 * k, color: c.brand)
                  else
                    TapIconView(
                      switch (sync.kind) {
                        PoolSessionSyncKind.conflict || PoolSessionSyncKind.unrelated => TapIcon.triangleAlert,
                        PoolSessionSyncKind.rejected => TapIcon.circleAlert,
                        PoolSessionSyncKind.unknown => TapIcon.clock,
                        PoolSessionSyncKind.disconnected => TapIcon.wifiOff,
                        PoolSessionSyncKind.revoked => TapIcon.shieldOff,
                        PoolSessionSyncKind.paused || PoolSessionSyncKind.sourcePaused => TapIcon.circleMinus,
                        PoolSessionSyncKind.rebuilt => TapIcon.circleAlert,
                        PoolSessionSyncKind.unchecked => TapIcon.circleDashed,
                        PoolSessionSyncKind.behind => TapIcon.cloudDownload,
                        PoolSessionSyncKind.sourceSwitched => TapIcon.gitBranch,
                        _ => TapIcon.folderTree,
                      },
                      size: 14 * k,
                      color: dotColor,
                    ),
                  Expanded(
                    child: Text(
                      sync.headline,
                      style: TapText.sans(12.5357, height: 18.0, weight: FontWeight.w600, color: c.fg),
                    ),
                  ),
                ],
              ),
              Text(
                sync.detail,
                style: TapText.sans(
                  11.6071,
                  height: 17.5,
                  color: sync.kind == PoolSessionSyncKind.rejected ? c.destructive : c.fg2,
                ),
              ),
            ],
          ),
        ),
        const PopDivider(),
        // 第一段：A 端看「本机文件夹」，B 端看「来源文件夹（只读）」
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 8 * k, hPad, 8 * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 5 * k,
            children: [
              Text(localOwner ? '本机文件夹' : '来源文件夹（${sync.serverName} · 只读）', style: sectionTitleStyle),
              if (localOwner) ...[
                if (localPath != null)
                  Text(
                    localPath,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.mono(10.6786, height: 15.5, color: c.mutedFg),
                  ),
                if (localPaused)
                  Text(localPauseLine, style: TapText.sans(11.1429, height: 16.5, color: c.warning))
                else if (localBranch != null || localDirtyText != null || localOpText != null)
                  Text(
                    [
                      if (localBranch != null)
                        '分支 $localBranch${(localGit?.isRepo == false || localShare?.isUnversioned == true) ? '（本地）' : ''}',
                      ?localDirtyText,
                      ?localOpText,
                    ].join(' · '),
                    style: TapText.sans(11.6071, height: 17.0, color: c.fg2),
                  ),
                if (_canCheckoutLocal || onOpenLocalSession != null)
                  Padding(
                    padding: EdgeInsets.only(top: 2 * k),
                    child: Wrap(
                      spacing: 6 * k,
                      runSpacing: 6 * k,
                      children: [
                        if (_canCheckoutLocal)
                          TapButton(
                            label: _checkingOut ? '正在切换…' : '切换本机分支',
                            icon: TapIcon.gitBranch,
                            small: true,
                            spin: _checkingOut,
                            block: touch,
                            onPressed: _checkingOut ? null : _openBranchPicker,
                          ),
                        if (onOpenLocalSession != null)
                          TapButton(
                            label: hasLocalSession ? '在本机打开会话' : '在本机新建会话',
                            small: true,
                            block: touch,
                            onPressed: onOpenLocalSession,
                          ),
                      ],
                    ),
                  ),
              ] else ...[
                if (sourceBranchLine.isNotEmpty)
                  Text(
                    sourceBranchLine,
                    style: TapText.sans(11.6071, height: 17.0, color: sync.isSourcePaused ? c.warning : c.fg2),
                  ),
                Text(
                  '切换来源分支或处理冲突请在「${sync.serverName}」上操作。',
                  style: TapText.sans(10.6786, height: 16.0, color: c.mutedFg),
                ),
              ],
            ],
          ),
        ),
        const PopDivider(),
        // 第二段：A 端看「远程副本」，B 端看「本地副本」
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 8 * k, hPad, 8 * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 5 * k,
            children: [
              Text(remoteSectionTitle, style: sectionTitleStyle),
              if (replica.branch != null && replica.branch!.isNotEmpty)
                Wrap(
                  spacing: 6 * k,
                  runSpacing: 4 * k,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    PoolBranchBadge(branch: replica.branch, versioned: replica.sourceVersioned),
                    if (replicaSummary != null)
                      Text('· $replicaSummary', style: TapText.sans(11.1429, height: 16.5, color: c.fg2)),
                  ],
                )
              else if (replicaSummary != null)
                Text(replicaSummary, style: TapText.sans(11.1429, height: 16.5, color: c.fg2)),
              if (pushBranchNote != null)
                Text(pushBranchNote, style: TapText.sans(10.6786, height: 16.0, color: c.mutedFg)),
              if (latestPush != null && (commit.isNotEmpty || pushTime != null))
                Text(
                  ['最近推送', if (commit.isNotEmpty) '提交 $commit', ?pushTime].join(' · '),
                  style: TapText.mono(10.6786, height: 16.0, color: c.mutedFg),
                ),
              if (feedback != null && feedback.isNotEmpty)
                Text(feedback, style: TapText.sans(11.1429, height: 16.5, color: c.fg2)),
              if (error != null && error.isNotEmpty)
                Text(error, style: TapText.sans(11.1429, height: 16.5, color: c.destructive)),
            ],
          ),
        ),
        const PopDivider(),
        if (onResolveLocalConflict != null)
          PopAction(
            icon: TapIcon.triangleAlert,
            label: '在本机处理冲突',
            flush: true,
            more: true,
            onTap: onResolveLocalConflict,
          ),
        if (sync.switchTargetBranch != null && (onSwitchBranch != null || switching))
          PopAction(
            icon: TapIcon.gitBranch,
            label: switching ? '正在切换到 ${sync.switchTargetBranch}…' : '切换到 ${sync.switchTargetBranch}',
            flush: true,
            onTap: switching ? null : onSwitchBranch,
          ),
        if (sync.isSourcePaused) ...[
          PopAction(icon: TapIcon.cloudDownload, label: localOwner ? '同步到远程' : '更新到最新', flush: true, onTap: null),
          PopAction(icon: TapIcon.arrowUpFromLine, label: localOwner ? '推送并写回本机' : '推送本地改动', flush: true, onTap: null),
        ] else ...[
          if (onPush != null)
            PopAction(
              icon: TapIcon.arrowUpFromLine,
              label: pushing
                  ? '正在推送并写回…'
                  : widget.pushOffline
                  ? '恢复连接后推送'
                  : (localOwner ? '推送并写回本机' : '推送本地改动'),
              flush: true,
              onTap: pushing ? null : onPush,
            ),
          if (widget.onCancelQueued != null)
            PopAction(
              icon: TapIcon.x,
              label: widget.replica.queuedPush?.waiting == true ? '取消等待中的推送' : '关闭自动推送的提示',
              flush: true,
              onTap: pushing ? null : widget.onCancelQueued,
            ),
          if (onUpdate != null)
            PopAction(
              icon: TapIcon.cloudDownload,
              label: updating ? '正在同步…' : (localOwner ? '同步到远程' : '更新到最新'),
              flush: true,
              onTap: updating ? null : onUpdate,
            ),
        ],
        if (sync.canRecheckPush)
          PopAction(
            icon: TapIcon.refreshCw,
            label: rechecking ? '正在查询…' : '重新查询结果',
            semanticsLabel: recheckLabel,
            flush: true,
            onTap: rechecking ? null : onRecheckPush,
          ),
        PopAction(
          icon: TapIcon.refreshCw,
          label: refreshing ? '正在检查状态…' : '重新检查状态',
          flush: true,
          onTap: refreshing ? null : onRefreshStatus,
        ),
        if (localOwner && onOpenLocalShareDetail != null)
          PopAction(icon: TapIcon.folderTree, label: '共享详情', flush: true, more: true, onTap: onOpenLocalShareDetail)
        else if (onOpenDetail != null)
          PopAction(icon: TapIcon.folderTree, label: '查看同步详情', flush: true, more: true, onTap: onOpenDetail),
      ],
    );
  }
}

class _SourceBranchRow extends StatefulWidget {
  const _SourceBranchRow({required this.branch, required this.busy, required this.pending, required this.onTap});

  final PoolSourceBranch branch;
  final bool busy;
  final bool pending;
  final VoidCallback? onTap;

  @override
  State<_SourceBranchRow> createState() => _SourceBranchRowState();
}

class _SourceBranchRowState extends State<_SourceBranchRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final b = widget.branch;
    final disabled = widget.onTap == null;
    final subtitle = b.inOtherWorktree
        ? '已在另一个工作树中签出'
        : b.subject.trim().isNotEmpty
        ? b.subject.trim()
        : null;
    final semantics = [b.name, if (b.current) '当前分支', if (b.inOtherWorktree) '已在另一个工作树中签出，不可切换'].join(' · ');

    return MouseRegion(
      cursor: disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: FocusTap(
        onTap: widget.onTap,
        radius: TapSizes.radiusSm,
        unit: k,
        child: Semantics(
          container: true,
          button: !disabled,
          enabled: !disabled,
          label: semantics,
          excludeSemantics: true,
          onTap: widget.onTap,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 38 : 30 * k),
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
              decoration: BoxDecoration(
                color: !disabled && _hover ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.85),
              ),
              child: Row(
                spacing: 7 * k,
                children: [
                  SizedBox(
                    width: 14 * k,
                    child: widget.pending
                        ? Spinner(size: 12 * k, color: c.brand)
                        : b.current
                        ? TapIconView(TapIcon.check, size: 13 * k, color: c.brand)
                        : TapIconView(
                            TapIcon.gitBranch,
                            size: 13 * k,
                            color: b.inOtherWorktree ? c.mutedFg.withValues(alpha: 0.55) : c.mutedFg,
                          ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      spacing: 1.5 * k,
                      children: [
                        Text(
                          b.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(
                            12.0,
                            height: 16.5,
                            weight: b.current ? FontWeight.w600 : FontWeight.w400,
                            color: b.inOtherWorktree ? c.mutedFg : c.fg,
                          ),
                        ),
                        if (subtitle != null)
                          Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(10.5, height: 14.5, color: c.mutedFg),
                          ),
                      ],
                    ),
                  ),
                  if (b.ahead > 0 || b.behind > 0)
                    Text(
                      [if (b.ahead > 0) '↑${b.ahead}', if (b.behind > 0) '↓${b.behind}'].join(' '),
                      style: TapText.mono(10.2, height: 14.0, color: c.mutedFg),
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

/// 會話輸入卡上方的「A 端有待处理的冲突」輕提示條（琥珀薄染＋琥珀邊，可點擊 × 暫時收起，狀態列膠囊仍常駐）。
class PoolConflictBanner extends StatelessWidget {
  const PoolConflictBanner({
    super.key,
    required this.serverName,
    required this.refreshing,
    this.localOwner = false,
    required this.onRefresh,
    this.onResolveLocal,
    this.onOpenDetail,
    required this.onDismiss,
  });

  final String serverName;
  final bool refreshing;
  final bool localOwner;
  final VoidCallback onRefresh;
  final VoidCallback? onResolveLocal;
  final VoidCallback? onOpenDetail;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    Color lab(Color a, double share, Color b) => mix(a, share, b, space: MixSpace.oklab);
    final bg = lab(c.warning, dark ? 0.14 : 0.08, c.panelBg);
    final border = lab(c.warning, dark ? 0.42 : 0.35, c.border);
    final textColor = lab(c.warning, dark ? 0.85 : 0.72, c.fg);

    return Container(
      margin: EdgeInsets.only(bottom: 6 * k),
      padding: EdgeInsets.fromLTRB(12 * k, 8 * k, 8 * k, 8 * k),
      decoration: BoxDecoration(
        color: bg,
        border: Border.all(color: border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: TapIconView(TapIcon.triangleAlert, size: 15 * k, color: c.warning),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6 * k,
              children: [
                Text(
                  localOwner || onResolveLocal != null
                      ? '存在写回冲突，本机改动已受保护。同步已暂停，远程副本仍可继续对话。'
                      : '共享目录在「$serverName」上有待处理的写回冲突，同步已暂停；仍可在本地副本继续对话。',
                  style: TapText.sans(11.6071, height: 17.5, color: textColor),
                ),
                Wrap(
                  spacing: 6 * k,
                  runSpacing: 4 * k,
                  children: [
                    if (onResolveLocal != null)
                      TapButton(label: '在本机处理冲突', primary: true, small: true, onPressed: onResolveLocal),
                    TapButton(
                      label: refreshing ? '正在检查…' : '重新检查',
                      small: true,
                      onPressed: refreshing ? null : onRefresh,
                    ),
                    if (onOpenDetail != null && onResolveLocal == null)
                      TapButton(label: '查看同步详情', small: true, onPressed: onOpenDetail),
                  ],
                ),
              ],
            ),
          ),
          Semantics(
            container: true,
            button: true,
            label: '暂时收起冲突提示',
            excludeSemantics: true,
            onTap: onDismiss,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onDismiss,
              child: ConstrainedBox(
                constraints: BoxConstraints(minWidth: touch ? 40 : 28 * k, minHeight: touch ? 40 : 28 * k),
                child: Center(
                  child: TapIconView(TapIcon.x, size: 14 * k, color: c.mutedFg),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 會話輸入卡上方（與右側欄「Git」頂端，[margin] 不同）的「「A 名称」上的共享文件夹有新版本」提示：品牌色淡底、品牌色
/// 30% 的邊（跟重新連接的提示同一種），右邊「更新」與「×」。本地與來源各有新的提交（[diverged]）時不給「更新」，改寫要先
/// 合併並給「在「Git」中处理」。更新沒成功時就地寫後端的說明與下一步（在「Git」中处理、查看同步详情）；失敗換成危險色。
/// 成功的結果由會話畫面用提醒浮出，這裡不留。
class PoolUpdateNote extends StatelessWidget {
  const PoolUpdateNote({
    super.key,
    required this.serverName,
    this.localOwner = false,
    this.updating = false,
    this.diverged = false,
    this.outcome,
    required this.onUpdate,
    this.onGit,
    this.onDetail,
    required this.onClose,
    this.margin,
  });

  final String serverName;
  final bool localOwner;

  /// 正在更新：寫「正在更新…」、不給按鈕。
  final bool updating;

  /// 本地與來源各有新的提交（見 [poolDiverged]）：一鍵更新完成不了。
  final bool diverged;

  /// 上一次更新沒成功的結果；null 時是一般的提示。
  final PoolActionOutcome? outcome;
  final VoidCallback onUpdate;

  /// 打開右側欄「Git」；已經在「Git」裡時不給。
  final VoidCallback? onGit;
  final VoidCallback? onDetail;

  /// 「×」：有結果時收起結果（回到一般的提示），不然忽略這個版本。
  final VoidCallback onClose;

  /// 外距：沒給時是輸入卡上方提示的下外距（手機 6、電腦 8）。
  final EdgeInsets? margin;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    const clear = Color(0x00000000);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final busy = updating;
    final shown = busy ? null : outcome;
    final failed = shown?.tone == PoolOutcomeTone.error;
    final accent = failed ? c.destructive : c.brand;
    final source = serverName.trim().isNotEmpty ? '「${serverName.trim()}」' : '来源';
    final (lead, rest) = busy
        ? (localOwner ? '正在将本机目录改动同步到远程…' : '正在更新$source上的共享文件夹…', '')
        : shown != null
        ? (shown.title ?? '', shown.title == null ? shown.text : '：${shown.text}')
        : diverged
        ? (localOwner ? '本机目录有新改动' : '$source上的共享文件夹有新版本', '。$poolDivergedText')
        : (localOwner ? '本机目录有新改动' : '$source上的共享文件夹有新版本', localOwner ? '。同步不会覆盖远程未提交的改动。' : '。更新不会覆盖本地未提交的改动。');
    final style = TapText.sans(
      11.6071,
      height: 17.9911,
      color: c.fg2,
    ).copyWith(leadingDistribution: TextLeadingDistribution.even);
    Widget action(String label, VoidCallback? onTap) => Semantics(
      container: true,
      child: TapTextButton(label: label, weight: FontWeight.w600, lineHeight: 1.55, onPressed: onTap),
    );
    // 要到「Git」處理（結果的下一步，或已分叉）時給「在「Git」中处理」；已經在「Git」裡或沒有下一步時給「查看同步详情」。
    final toGit = shown != null ? shown.needsGit : diverged;
    final gitStep = toGit && onGit != null;
    final buttons = <Widget>[
      if (!busy && shown == null && !diverged) action(localOwner ? '同步到远程' : '更新', onUpdate),
      if (!busy && (shown != null || diverged)) ...[
        if (gitStep) action('在「Git」中处理', onGit),
        if (!gitStep && onDetail != null) action('查看同步详情', onDetail),
      ],
      if (!busy)
        TouchHitPad(
          minWidth: UiScale.touchOf(context) ? 36 : 0,
          minHeight: UiScale.touchOf(context) ? 36 : 0,
          child: InspIconButton(
            icon: TapIcon.x,
            label: shown != null || diverged ? '关闭提示' : '忽略，这次不更新',
            small: true,
            onTap: onClose,
          ),
        ),
    ];
    final icon = busy
        ? Spinner(size: 14 * k, color: accent, stroke: 1.75)
        : TapIconView(
            switch (shown?.tone) {
              null when diverged => TapIcon.triangleAlert,
              null => TapIcon.cloudDownload,
              PoolOutcomeTone.error || PoolOutcomeTone.warning => TapIcon.triangleAlert,
              _ => TapIcon.info,
            },
            size: 14 * k,
            color: accent,
          );
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        margin: margin ?? EdgeInsets.only(bottom: (mobile ? 6 : 8) * k),
        padding: mobile
            ? EdgeInsets.fromLTRB(10 * k, 5 * k, 4 * k, 5 * k)
            : EdgeInsets.fromLTRB(12 * k, 7 * k, 6 * k, 7 * k),
        decoration: BoxDecoration(
          color: failed ? mix(c.destructive, 0.07, clear) : c.brandSoft,
          border: Border.all(color: failed ? mix(c.destructive, 0.35, clear) : mix(c.brand, 0.3, clear), width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: LayoutBuilder(
          builder: (context, box) {
            final stacked = box.maxWidth / k < 440;
            final message = Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 圖示對著第一行（往下 3 × 介面縮放）。只是裝飾：SVG 預設帶「圖片」的讀屏旗標，會併進整條提示，
                // 網頁版因此把提示當成圖片，讀不到文字，也不會播報。
                Padding(
                  padding: const EdgeInsets.only(top: 2.7857),
                  child: ExcludeSemantics(child: icon),
                ),
                SizedBox(width: 7 * k),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        if (lead.isNotEmpty)
                          TextSpan(
                            text: lead,
                            style: style.copyWith(
                              fontWeight: tapWeight(FontWeight.w600),
                              color: failed ? c.destructive : mix(c.brand, 0.7, c.fg),
                            ),
                          ),
                        if (rest.isNotEmpty) TextSpan(text: rest),
                      ],
                    ),
                    style: style,
                  ),
                ),
              ],
            );
            final actionRow = Row(
              mainAxisSize: stacked ? MainAxisSize.max : MainAxisSize.min,
              mainAxisAlignment: stacked ? MainAxisAlignment.end : MainAxisAlignment.start,
              children: [
                for (final (index, button) in buttons.indexed) ...[if (index > 0) SizedBox(width: 2 * k), button],
              ],
            );
            if (stacked) {
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * k,
                children: [message, if (buttons.isNotEmpty) actionRow],
              );
            }
            return Row(
              children: [
                Expanded(child: message),
                if (buttons.isNotEmpty) ...[SizedBox(width: 10 * k), actionRow],
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 遠端任務輪次結束／空閒後，若遠端工作區仍有未推送的改動，在輸入卡上方呈現的非干擾寫回提示列（絕不自動提交或推送）。
class PoolUnpushedNoticeBar extends StatelessWidget {
  const PoolUnpushedNoticeBar({
    super.key,
    required this.dirty,
    required this.ahead,
    this.source,
    this.pushing = false,
    this.preparing = false,
    this.offline = false,
    this.outcome,
    required this.onPush,
    required this.onClose,
  });

  final int dirty;
  final int ahead;

  /// 直接在執行端打開的會話：來源執行內核的名稱。null 是在主導端看遠端會話，寫回的是「本机」。
  final String? source;
  final bool pushing;

  /// 還在讀要推送的改動，尚未開始推送。
  final bool preparing;

  /// 連不上來源：推送會先記下，恢復連線後送出。
  final bool offline;
  final PoolActionOutcome? outcome;
  final VoidCallback onPush;
  final VoidCallback onClose;

  String get _target => source == null ? '写回本机' : '到「$source」';

  String _summaryText() {
    final parts = [if (dirty > 0) '$dirty 项改动', if (ahead > 0) '$ahead 个提交'].join('与 ');
    if (offline) return '来源未连接，共 $parts 尚未推送，可先记录并在恢复连接后自动送出';
    if (dirty == 0) return '${source == null ? '远程' : '本地'}已有 $ahead 个提交尚未推送$_target';
    return '${source == null ? '远程任务' : '任务'}已暂停或完成，共 $parts尚未推送$_target';
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    const clear = Color(0x00000000);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final shown = pushing ? null : outcome;
    final failed = shown?.tone == PoolOutcomeTone.error;
    final warned = shown?.tone == PoolOutcomeTone.warning;
    final accent = failed ? c.destructive : (warned ? c.warning : c.brand);
    final text = preparing
        ? '正在读取要推送的改动…'
        : pushing
        ? (source == null ? '正在推送改动并写回本机…' : '正在推送改动$_target…')
        : shown != null
        ? [if (shown.title != null && shown.title!.isNotEmpty) '${shown.title}：', shown.text].join()
        : _summaryText();
    final style = TapText.sans(
      11.6071,
      height: 17.9911,
      color: failed ? c.destructive : c.fg2,
    ).copyWith(leadingDistribution: TextLeadingDistribution.even);

    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        margin: EdgeInsets.only(bottom: (mobile ? 6 : 8) * k),
        padding: mobile
            ? EdgeInsets.fromLTRB(10 * k, 6 * k, 4 * k, 6 * k)
            : EdgeInsets.fromLTRB(12 * k, 7 * k, 6 * k, 7 * k),
        decoration: BoxDecoration(
          color: failed
              ? mix(c.destructive, 0.07, clear)
              : warned
              ? mix(c.warning, 0.09, clear)
              : c.brandSoft,
          border: Border.all(
            color: failed
                ? mix(c.destructive, 0.35, clear)
                : warned
                ? mix(c.warning, 0.38, clear)
                : mix(c.brand, 0.30, clear),
            width: k,
          ),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: LayoutBuilder(
          builder: (context, box) {
            final stacked = box.maxWidth / k < 440;
            final message = Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2.7857),
                  child: ExcludeSemantics(
                    child: pushing
                        ? Spinner(size: 14 * k, color: accent, stroke: 1.75)
                        : TapIconView(
                            failed || warned ? TapIcon.triangleAlert : TapIcon.arrowUpFromLine,
                            size: 14 * k,
                            color: accent,
                          ),
                  ),
                ),
                SizedBox(width: 7 * k),
                Expanded(child: Text(text, style: style)),
              ],
            );
            final actions = Row(
              mainAxisSize: stacked ? MainAxisSize.max : MainAxisSize.min,
              mainAxisAlignment: stacked ? MainAxisAlignment.end : MainAxisAlignment.start,
              spacing: 4 * k,
              children: [
                // 改動在確認後變了：重新列出目前的改動再確認。
                if (!pushing && (shown == null || shown.reconfirm))
                  Semantics(
                    container: true,
                    child: TapButton(
                      label: shown != null
                          ? '重新确认'
                          : offline
                          ? '恢复连接后推送'
                          : (source == null ? '推送并写回本机' : '推送本地改动'),
                      primary: true,
                      small: true,
                      onPressed: onPush,
                    ),
                  ),
                if (!pushing)
                  TouchHitPad(
                    minWidth: UiScale.touchOf(context) ? 36 : 0,
                    minHeight: UiScale.touchOf(context) ? 36 : 0,
                    child: InspIconButton(
                      icon: TapIcon.x,
                      label: shown != null ? '关闭提示' : '暂时收起未写回提示',
                      small: true,
                      onTap: onClose,
                    ),
                  ),
              ],
            );
            if (stacked) {
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * k,
                children: [message, actions],
              );
            }
            return Row(
              children: [
                Expanded(child: message),
                SizedBox(width: 10 * k),
                actions,
              ],
            );
          },
        ),
      ),
    );
  }
}
