// 核心池 A／B 端畫面共用零件：狀態膠囊、提示橫幅、排除規則編輯器與對端名稱／時間顯示。
// 所有色值皆由目前主題的 TapTheme.colorsOf(context) 與 oklab 混色衍生，不寫死色值。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart' as sys_clock;
import 'package:flutter/widgets.dart';

import '../../logic/format.dart' show clock, relativeTime;
import '../../logic/pool.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart';
import '../../ui/float_portal.dart';
import '../../ui/form.dart' show cssPx, Disclosure;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone, MiniProgress;
import '../../ui/theme_surface.dart';
import '../../ui/ui_scale.dart';
import 'parts.dart';

/// A 端共享狀態對應的語意色調。
MetricTone poolShareTone(String state) => switch (state) {
  'active' => MetricTone.success,
  'blocked' || 'missing' => MetricTone.warning,
  _ => MetricTone.neutral,
};

/// 寫回事務狀態對應的語意色調。
MetricTone poolTxTone(String state) => switch (state) {
  'synced' || 'resolved' => MetricTone.success,
  'recovery_required' => MetricTone.warning,
  'aborted' => MetricTone.destructive,
  'prepared' || 'accepted' || 'applying' => MetricTone.brand,
  _ => MetricTone.neutral,
};

/// 共享狀態膠囊。
class PoolSharePill extends StatelessWidget {
  const PoolSharePill({super.key, required this.state, this.compact = false});

  final String state;
  final bool compact;

  @override
  Widget build(BuildContext context) => MetricPill(
    text: poolShareStateLabel(state),
    tone: poolShareTone(state),
    dot: state == 'active' || state == 'blocked',
    compact: compact,
  );
}

/// 寫回事務狀態膠囊。
class PoolTxPill extends StatelessWidget {
  const PoolTxPill({super.key, required this.state, this.compact = true});

  final String state;
  final bool compact;

  @override
  Widget build(BuildContext context) => MetricPill(
    text: poolTxStateLabel(state),
    tone: poolTxTone(state),
    dot: state == 'recovery_required',
    compact: compact,
  );
}

/// B 端副本狀態對應的語意色調。
MetricTone poolReplicaTone(String state) => switch (state) {
  'ready' => MetricTone.success,
  'cloning' => MetricTone.brand,
  'blocked' || 'rebuilt' || 'missing' => MetricTone.warning,
  _ => MetricTone.neutral,
};

/// B 端推送收據狀態對應的語意色調。
MetricTone poolPushTone(String state) => switch (state) {
  'synced' || 'resolved' => MetricTone.success,
  'applying' => MetricTone.brand,
  'conflict' => MetricTone.warning,
  'not_received' => MetricTone.destructive,
  _ => MetricTone.neutral,
};

/// B 端共享副本狀態膠囊。
class PoolReplicaPill extends StatelessWidget {
  const PoolReplicaPill({super.key, required this.state, this.serverName, this.compact = true});

  final String state;
  final String? serverName;
  final bool compact;

  @override
  Widget build(BuildContext context) => MetricPill(
    text: poolReplicaStateLabel(state, serverName: serverName),
    tone: poolReplicaTone(state),
    dot: state == 'ready' || state == 'blocked',
    compact: compact,
  );
}

/// B 端推送收據狀態膠囊。
class PoolPushPill extends StatelessWidget {
  const PoolPushPill({super.key, required this.state, this.serverName, this.resolution, this.compact = true});

  final String state;
  final String? serverName;
  final String? resolution;
  final bool compact;

  @override
  Widget build(BuildContext context) => MetricPill(
    text: poolPushStateLabel(state, serverName: serverName, resolution: resolution),
    tone: poolPushTone(state),
    dot: state == 'synced' || state == 'conflict',
    compact: compact,
  );
}

/// 分支名顯示元件：`versioned == false` 時在分支名旁加「本地」標籤，點擊或滑鼠停留顯示「来源文件夹未使用 Git」。
/// 只依 [versioned] 判斷，不推測分支名；舊版核心省略（null）或 Git 倉庫（true）時不顯示「本地」標籤。
class PoolBranchBadge extends StatelessWidget {
  const PoolBranchBadge({
    super.key,
    required this.branch,
    this.versioned,
    this.suffix,
    this.compact = true,
    this.showIcon = true,
  });

  final String? branch;
  final bool? versioned;
  final String? suffix;
  final bool compact;
  final bool showIcon;

  @override
  Widget build(BuildContext context) {
    final name = branch?.trim() ?? '';
    if (name.isEmpty) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final extra = suffix ?? '';
    final showLocal = versioned == false;
    final textStyle = TapText.mono(compact ? 11.1429 : 11.6071, height: 16.5, color: c.fg2);
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4 * k,
      children: [
        if (showIcon)
          ExcludeSemantics(
            child: TapIconView(TapIcon.gitBranch, size: (compact ? 11.5 : 12.5) * k, color: c.mutedFg),
          ),
        if (!showLocal)
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 200 * k),
            child: Text(
              extra.isNotEmpty ? '$name$extra' : name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textStyle,
            ),
          )
        else ...[
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 140 * k),
            child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: textStyle),
          ),
          const _PoolLocalTag(),
          if (extra.isNotEmpty) Text(extra, maxLines: 1, overflow: TextOverflow.ellipsis, style: textStyle),
        ],
      ],
    );
  }
}

/// 非 Git 共享資料夾的「本地」標籤：滑鼠停留或點擊展開說明「来源文件夹未使用 Git」。
class _PoolLocalTag extends StatefulWidget {
  const _PoolLocalTag();

  static const tipText = '来源文件夹未使用 Git';

  @override
  State<_PoolLocalTag> createState() => _PoolLocalTagState();
}

class _PoolLocalTagState extends State<_PoolLocalTag> {
  final _portal = FloatPortalController();
  var _hover = false;
  var _pinned = false;

  bool get _shown => _hover || _pinned;

  void _syncPortal() {
    if (!mounted) return;
    if (_shown && !_portal.isShowing) {
      setState(_portal.show);
    } else if (!_shown && _portal.isShowing) {
      setState(_portal.hide);
    }
  }

  void _togglePin() {
    _pinned = !_pinned;
    _syncPortal();
  }

  void _close() {
    if (!_pinned && !_hover) return;
    _pinned = false;
    _hover = false;
    _syncPortal();
  }

  Widget _buildTip(BuildContext context, OverlayChildLayoutInfo info) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final viewSize = MediaQuery.sizeOf(context);
    final maxWidth = math.min(220 * k, viewSize.width - 16 * k);
    final left = math.max(8 * k, math.min(anchor.left, viewSize.width - maxWidth - 8 * k));
    final showAbove = anchor.bottom + 44 * k > viewSize.height && anchor.top > 48 * k;
    return Positioned(
      left: left,
      top: showAbove ? null : anchor.bottom + 4 * k,
      bottom: showAbove ? viewSize.height - anchor.top + 4 * k : null,
      child: IgnorePointer(
        child: Container(
          constraints: BoxConstraints(maxWidth: maxWidth),
          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
          decoration: surfaceDecoration(
            context,
            paint: ThemePaints.of(context).panel,
            color: c.panelBg,
            border: Border.all(color: c.border, width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            boxShadow: theme.shadows.shadowFloat,
            inset: theme.shadows.floatInset,
          ),
          child: Text(_PoolLocalTag.tipText, style: TapText.sans(11.1429, height: 16.5, color: c.fg2)),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return TapRegion(
      onTapOutside: (_) {
        if (_pinned) {
          _pinned = false;
          _syncPortal();
        }
      },
      child: FloatPortal.layoutBuilder(
        controller: _portal,
        onPop: _close,
        overlayChildBuilder: _buildTip,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) {
            _hover = true;
            _syncPortal();
          },
          onExit: (_) {
            _hover = false;
            _syncPortal();
          },
          child: Semantics(
            container: true,
            button: true,
            label: '本地，${_PoolLocalTag.tipText}',
            excludeSemantics: true,
            onTap: _togglePin,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _togglePin,
              child: Container(
                padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 1 * k),
                decoration: BoxDecoration(
                  color: c.muted,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: Text(
                  '本地',
                  style: TapText.sans(10.6786, height: 15.0, weight: FontWeight.w500, color: c.fg2),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 含分支名稱的小按鈕：短分支名維持行內單行外觀，長分支名放不下時改以撐滿寬度換行（保留完整讀屏名稱），
/// 避免手機寬度或設定橫幅內的按鈕溢出。
class PoolBranchButton extends StatelessWidget {
  const PoolBranchButton({
    super.key,
    required this.label,
    this.primary = false,
    this.spin = false,
    this.maxWidth,
    this.onPressed,
  });

  final String label;
  final bool primary;
  final bool spin;

  /// 父層未限制最大寬度（例如電腦版橫幅的橫向排列）時採用的寬度上限。
  final double? maxWidth;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final scaler = MediaQuery.textScalerOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final cap = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : (maxWidth != null ? maxWidth! * k : double.infinity);
        var wrap = false;
        if (cap.isFinite) {
          final style = DefaultTextStyle.of(context).style
              .merge(TapText.sans(11.6071, height: 11.6071 * 1.5, weight: TapType.button, letterSpacing: noSpacing));
          final painter = TextPainter(
            text: TextSpan(text: TapType.buttonCase.apply(label), style: style),
            textDirection: Directionality.of(context),
            textScaler: scaler,
            maxLines: 1,
          )..layout();
          // 小按鈕左右內距 20 + 邊框 2 + 轉圈與間距 24 + 主題字距安全餘量 8。
          final needed = painter.width + (spin ? 54 : 30) * k;
          painter.dispose();
          wrap = needed > cap;
        }
        final button = TapButton(
          label: label,
          primary: primary,
          small: true,
          block: wrap,
          spin: spin,
          onPressed: onPressed,
        );
        if (!wrap) return button;
        return SizedBox(width: cap, child: button);
      },
    );
  }
}

/// 開新會話與副本頁共用的原位確認卡片：
/// - 預設建構子：來源已切換分支（`POST /pool/execute` 回 409 `branch_choice`）時的分支選擇；
/// - [PoolBranchChoiceCard.archive]：來源重建共享歷史後重新取得副本回 409 `archive_confirmation_required`
///   時的舊副本封存確認（開新會話沿用同一位置與樣式，副本頁原位顯示，不從底部滑出）。
class PoolBranchChoiceCard extends StatelessWidget {
  const PoolBranchChoiceCard({
    super.key,
    required this.serverName,
    required PoolBranchChoicePrompt this.prompt,
    required this.busy,
    this.busyMode,
    this.error,
    required VoidCallback this.onFollow,
    required VoidCallback this.onKeep,
  }) : archivePrompt = null,
       archiveUpdated = false,
       onArchiveConfirm = null,
       onCancel = null;

  const PoolBranchChoiceCard.archive({
    super.key,
    required PoolArchivePrompt this.archivePrompt,
    this.archiveUpdated = false,
    required this.busy,
    this.error,
    this.onArchiveConfirm,
    this.onCancel,
  }) : serverName = '',
       prompt = null,
       busyMode = null,
       onFollow = null,
       onKeep = null;

  final String serverName;
  final PoolBranchChoicePrompt? prompt;
  final PoolArchivePrompt? archivePrompt;
  final bool archiveUpdated;
  final bool busy;

  /// 正在送出中的選擇方式（`follow` | `keep` | null）。
  final String? busyMode;

  /// 上一次選擇或封存失敗時後端回傳的說明（例如 `dirty`、`busy_session`、`directory_in_use`）。
  final String? error;
  final VoidCallback? onFollow;
  final VoidCallback? onKeep;
  final VoidCallback? onArchiveConfirm;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final archive = archivePrompt;
    if (archive != null) return _buildArchive(context, archive);
    final branchPrompt = prompt!;
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final target = serverName.trim().isNotEmpty ? serverName.trim() : '远程执行内核';
    final bg = mix(c.brand, dark ? 0.12 : 0.06, c.panelBg, space: MixSpace.oklab);
    final border = mix(c.brand, dark ? 0.38 : 0.30, c.border, space: MixSpace.oklab);
    final followBusy = busy && busyMode == 'follow';
    final keepBusy = busy && busyMode == 'keep';

    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        margin: EdgeInsets.only(bottom: 8 * k),
        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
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
              child: ExcludeSemantics(
                child: TapIconView(TapIcon.gitBranch, size: 15 * k, color: c.brand),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  Text(
                    '「$target」上的副本在 ${branchPrompt.replicaBranch}，本机当前在 ${branchPrompt.sourceBranch}。要在哪个分支开始？',
                    style: TapText.sans(12.0714, height: 18.0, weight: FontWeight.w500, color: c.fg),
                  ),
                  if (error != null && error!.isNotEmpty)
                    Text(error!, style: TapText.sans(11.6071, height: 17.5, color: c.destructive)),
                  Wrap(
                    spacing: 8 * k,
                    runSpacing: 6 * k,
                    children: [
                      PoolBranchButton(
                        label: followBusy ? '正在切换到 ${branchPrompt.sourceBranch}…' : '切换到 ${branchPrompt.sourceBranch}',
                        primary: true,
                        spin: followBusy,
                        onPressed: busy ? null : onFollow,
                      ),
                      PoolBranchButton(
                        label: keepBusy ? '正在启动…' : '继续使用 ${branchPrompt.replicaBranch}',
                        spin: keepBusy,
                        onPressed: busy ? null : onKeep,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildArchive(BuildContext context, PoolArchivePrompt archive) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final accent = c.warning;
    final bg = mix(accent, dark ? 0.14 : 0.08, c.panelBg, space: MixSpace.oklab);
    final border = mix(accent, dark ? 0.42 : 0.35, c.border, space: MixSpace.oklab);
    final headline = archive.hasActiveSessions
        ? (archive.message.trim().isNotEmpty
              ? archive.message.trim()
              : '来源已重建共享历史，当前有 ${archive.sessions} 个正在使用此副本的会话。请先结束这些会话，再重新取得副本。')
        : archiveUpdated
        ? (archive.message.trim().isNotEmpty ? archive.message.trim() : '本地副本改动在确认后有变化，请重新查看并确认后再封存旧副本并重新取得。')
        : '来源已重建共享历史，重新取得前需要将现有本地副本封存保留。请确认以下内容：';

    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        margin: EdgeInsets.only(bottom: 8 * k),
        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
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
              child: ExcludeSemantics(
                child: TapIconView(TapIcon.triangleAlert, size: 15 * k, color: accent),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  Text(
                    headline,
                    style: TapText.sans(12.0714, height: 18.0, weight: FontWeight.w500, color: c.fg),
                  ),
                  if (archive.hasActiveSessions) ...[
                    Text(
                      '正在使用此副本的会话：${archive.sessions} 个（请先在会话列表中结束这些会话）',
                      style: TapText.sans(11.6071, height: 17.5, color: c.fg2),
                    ),
                  ] else ...[
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 4 * k,
                      children: [
                        if (archive.dirty > 0)
                          Text(
                            '未提交或未追踪的文件：${archive.dirty} 个',
                            style: TapText.sans(11.6071, height: 17.5, color: c.fg2),
                          ),
                        for (final item in archive.unpushed)
                          Text(
                            '分支 ${item.branch}：${item.commits} 个未推送提交',
                            style: TapText.sans(11.6071, height: 17.5, color: c.fg2),
                          ),
                        if (archive.unreadable)
                          Text(
                            '无法完整读取旧副本的本地改动状态，确认后旧副本目录仍会原样封存保留。',
                            style: TapText.sans(11.6071, height: 17.5, color: c.fg2),
                          ),
                        if (archive.archivePath.isNotEmpty)
                          Text('封存位置：${archive.archivePath}', style: TapText.mono(11.1429, height: 17.0, color: c.fg2)),
                      ],
                    ),
                  ],
                  if (error != null && error!.isNotEmpty)
                    Text(error!, style: TapText.sans(11.6071, height: 17.5, color: c.destructive)),
                  Wrap(
                    spacing: 8 * k,
                    runSpacing: 6 * k,
                    children: [
                      if (!archive.hasActiveSessions && onArchiveConfirm != null)
                        TapButton(
                          label: busy ? '正在封存并重新取得…' : '封存并重新取得',
                          primary: true,
                          small: true,
                          spin: busy,
                          onPressed: busy ? null : onArchiveConfirm,
                        ),
                      if (onCancel != null)
                        TapButton(
                          label: archive.hasActiveSessions ? '关闭' : '取消',
                          small: true,
                          onPressed: busy ? null : onCancel,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 橫幅提示框（琥珀衝突／敏感檔提醒、品牌色中轉唯讀、成功綠、危險紅或中性說明）。
/// 讀屏：整條是一個節點（標題、正文與說明照順序讀），[trailing] 的按鈕另成節點；圖示只是裝飾，不進讀屏樹
/// （SVG 預設帶「圖片」旗標，併進整條時網頁版會把提示當成圖片，連按鈕一起變成一個節點）。
class PoolNoticeBanner extends StatelessWidget {
  const PoolNoticeBanner({
    super.key,
    required this.tone,
    required this.icon,
    this.title,
    required this.body,
    this.extra,
    this.trailing,
    this.live = false,
  });

  final MetricTone tone;
  final TapIcon icon;
  final String? title;
  final String body;
  final Widget? extra;
  final Widget? trailing;

  /// 操作結果這類會換內容的提示：內容改變時讀屏播報。
  final bool live;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    Color lab(Color a, double share, Color b) => mix(a, share, b, space: MixSpace.oklab);
    final (bg, border, accent, titleColor) = switch (tone) {
      MetricTone.warning => (
        lab(c.warning, dark ? 0.14 : 0.08, c.panelBg),
        lab(c.warning, dark ? 0.42 : 0.35, c.border),
        c.warning,
        lab(c.warning, dark ? 0.85 : 0.72, c.fg),
      ),
      MetricTone.destructive => (
        lab(c.destructive, dark ? 0.14 : 0.07, c.panelBg),
        lab(c.destructive, dark ? 0.42 : 0.35, c.border),
        c.destructive,
        lab(c.destructive, dark ? 0.88 : 0.78, c.fg),
      ),
      MetricTone.success => (
        lab(c.success, dark ? 0.14 : 0.08, c.panelBg),
        lab(c.success, dark ? 0.40 : 0.32, c.border),
        c.success,
        lab(c.success, dark ? 0.84 : 0.72, c.fg),
      ),
      MetricTone.brand => (
        lab(c.brand, dark ? 0.14 : 0.07, c.panelBg),
        lab(c.brand, dark ? 0.38 : 0.30, c.border),
        c.brand,
        lab(c.brand, dark ? 0.85 : 0.80, c.fg),
      ),
      MetricTone.neutral => (c.muted, c.border, c.mutedFg, c.fg),
    };
    final mobile = UiScale.mobileOf(context);
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4 * k,
      children: [
        if (title != null)
          Text(
            title!,
            style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: titleColor),
          ),
        Text(body, style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
        if (extra != null)
          Padding(
            padding: EdgeInsets.only(top: 4 * k),
            child: extra!,
          ),
        if (mobile && trailing != null)
          Padding(
            padding: EdgeInsets.only(top: 6 * k),
            child: Semantics(container: true, child: trailing!),
          ),
      ],
    );
    return Semantics(
      container: true,
      liveRegion: live,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 12 * k),
        decoration: BoxDecoration(
          color: bg,
          border: Border.all(color: border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 2 * k),
              child: ExcludeSemantics(
                child: TapIconView(icon, size: 16 * k, color: accent),
              ),
            ),
            Expanded(child: content),
            if (!mobile && trailing != null) Semantics(container: true, child: trailing!),
          ],
        ),
      ),
    );
  }
}

/// 「按 .gitignore 排除」開關的標題、說明與開啟確認文案（簡體中文書面語）。
const poolGitignoreSwitchTitle = '按 .gitignore 排除';
const poolGitignoreSwitchNote = '读取文件夹中各层的 .gitignore 与 .git/info/exclude，规则更改后在下次同步时生效。';
const poolGitignoreEnableConfirm =
    '开启后，之后的快照将按文件夹中各层的 .gitignore 与 .git/info/exclude 排除文件。对方副本中新被排除的文件将在下次拉取时移除；已经进入共享历史的文件不会删除。';

/// 排除規則編輯器：唯讀內建排除說明 + 按 `.gitignore` 排除開關 + 常用預設多選標籤 + 自訂多行等寬輸入框。
class PoolExcludeEditor extends StatefulWidget {
  const PoolExcludeEditor({
    super.key,
    required this.useGitignore,
    required this.onToggleGitignore,
    required this.selectedPresets,
    required this.onTogglePreset,
    required this.customController,
    this.error,
    this.readOnly = false,
  });

  final bool useGitignore;
  final ValueChanged<bool> onToggleGitignore;
  final Set<String> selectedPresets;
  final ValueChanged<String> onTogglePreset;
  final TextEditingController customController;
  final String? error;
  final bool readOnly;

  @override
  State<PoolExcludeEditor> createState() => _PoolExcludeEditorState();
}

class _PoolExcludeEditorState extends State<PoolExcludeEditor> {
  final _customFocus = FocusNode();

  @override
  void dispose() {
    _customFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12 * k,
      children: [
        Container(
          padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
          decoration: BoxDecoration(
            color: c.muted,
            border: Border.all(color: c.border, width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 4 * k,
            children: [
              Text(
                '始终排除（不可取消）',
                style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w600, color: c.fg),
              ),
              Text(
                '任何层级的 .git/、符号链接、子模块与 .gitmodules。本机原有 Git 仓库与符号链接不会进入共享快照，写回时原样保留。',
                style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
              ),
            ],
          ),
        ),
        SettingsCard(
          children: [
            SettingSwitch(
              title: poolGitignoreSwitchTitle,
              note: poolGitignoreSwitchNote,
              value: widget.useGitignore,
              onChanged: widget.readOnly ? null : widget.onToggleGitignore,
            ),
          ],
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8 * k,
          children: [
            Text('常用排除预设', style: settingsTitleStyle(c)),
            Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                for (final preset in poolExcludePresets)
                  _ExcludeChip(
                    label: preset,
                    selected: widget.selectedPresets.contains(preset),
                    enabled: !widget.readOnly,
                    minHeight: touch ? 40 : 30 * k,
                    onTap: () => widget.onTogglePreset(preset),
                  ),
              ],
            ),
          ],
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6 * k,
          children: [
            Text('自定义排除规则', style: settingsTitleStyle(c)),
            Semantics(
              label: '自定义排除规则，每行一条',
              child: FieldBox(
                controller: widget.customController,
                focus: _customFocus,
                mono: true,
                lines: 4,
                placeholder: '每行一条，例如：secrets/ 或 *.sqlite3',
              ),
            ),
            if (widget.error != null) FormError(widget.error!),
          ],
        ),
      ],
    );
  }
}

class _ExcludeChip extends StatelessWidget {
  const _ExcludeChip({
    required this.label,
    required this.selected,
    required this.enabled,
    required this.minHeight,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool enabled;
  final double minHeight;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final bg = selected ? mix(c.brand, dark ? 0.18 : 0.11, c.panelBg, space: MixSpace.oklab) : c.panelBg;
    final border = selected ? mix(c.brand, dark ? 0.55 : 0.45, c.border, space: MixSpace.oklab) : c.border;
    final fg = selected ? mix(c.brand, dark ? 0.86 : 0.80, c.fg, space: MixSpace.oklab) : c.fg2;
    return FocusTap(
      onTap: enabled ? onTap : null,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        button: true,
        toggled: selected,
        enabled: enabled,
        label: '排除规则 $label，${selected ? '已勾选' : '未勾选'}',
        excludeSemantics: true,
        onTap: enabled ? onTap : null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? onTap : null,
          child: Container(
            constraints: BoxConstraints(minHeight: minHeight, minWidth: 40),
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 5 * k),
            decoration: BoxDecoration(
              color: bg,
              border: Border.all(color: border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 5 * k,
              children: [
                if (selected) TapIconView(TapIcon.check, size: 12 * k, stroke: 2.2, color: fg),
                Text(label, style: TapText.mono(11.6071, height: 16.5, color: fg)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 依已登記對端資料解析顯示名稱；找不到時退回截短的 backendId。
String poolPeerName(String? backendId, Map<String, PoolPeer> peersById) {
  if (backendId == null || backendId.isEmpty) return '未知执行内核';
  final peer = peersById[backendId];
  if (peer != null && peer.name.trim().isNotEmpty) return peer.name.trim();
  return backendId.length > 10 ? backendId.substring(0, 8) : backendId;
}

/// 格式化毫秒時間（過去七日內用相對時間並補「前」字，未來與較久用日期時間）。
String formatPoolTime(int ms) {
  if (ms <= 0) return '尚未记录';
  final now = sys_clock.clock.now().millisecondsSinceEpoch;
  if (now - ms < 7 * 24 * 60 * 60 * 1000 && now >= ms) {
    final rel = relativeTime(ms, now);
    if (rel == '刚刚') return rel;
    if (rel.endsWith('分钟') || rel.endsWith('小时') || rel.endsWith('天')) return '$rel前';
    return rel;
  }
  return clock(ms, now);
}

/// 拆分既有規則為預設勾選集合與自訂多行文字。
({Set<String> presets, String customText}) splitPoolExcludes(List<String> rules) {
  final presetSet = poolExcludePresets.toSet();
  final selected = <String>{};
  final custom = <String>[];
  for (final rule in rules) {
    final trimmed = rule.trim();
    if (trimmed.isEmpty) continue;
    if (presetSet.contains(trimmed)) {
      selected.add(trimmed);
    } else {
      custom.add(trimmed);
    }
  }
  return (presets: selected, customText: custom.join('\n'));
}

/// 正在取得副本：進度條、目前的階段與已接收的大小，右邊「取消」。還沒讀到進度（或舊版後端）時只寫 [fallback]。
class PoolTransferLine extends StatelessWidget {
  const PoolTransferLine({super.key, required this.transfer, required this.fallback, this.writable = true});

  final PoolTransfer transfer;
  final String fallback;
  final bool writable;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return ListenableBuilder(
      listenable: transfer,
      builder: (context, _) {
        final progress = transfer.value;
        final label = transfer.cancelling ? '正在取消…' : progress?.label ?? fallback;
        return Row(
          spacing: 10 * k,
          children: [
            Expanded(
              child: Semantics(
                container: true,
                liveRegion: true,
                label: label,
                excludeSemantics: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 5 * k,
                  children: [
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(
                        11.6071,
                        height: 17.0,
                        color: c.fg2,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                    LayoutBuilder(
                      builder: (context, box) =>
                          MiniProgress(share: progress?.share ?? 0, width: box.maxWidth / k, height: 4, color: c.brand),
                    ),
                  ],
                ),
              ),
            ),
            if (writable && (transfer.cancellable || transfer.cancelling))
              TapButton(
                label: '取消',
                small: true,
                onPressed: transfer.cancelling ? null : () => unawaited(transfer.cancel()),
              ),
          ],
        );
      },
    );
  }
}

/// 收起的次要內容，點標題展開；自己記著開合。
class PoolFold extends StatefulWidget {
  const PoolFold({super.key, required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  State<PoolFold> createState() => _PoolFoldState();
}

class _PoolFoldState extends State<PoolFold> {
  var _open = false;

  @override
  Widget build(BuildContext context) => Disclosure(
    summary: widget.title,
    open: _open,
    onToggle: () => setState(() => _open = !_open),
    child: widget.child,
  );
}
