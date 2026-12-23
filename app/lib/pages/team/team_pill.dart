// 統籌對話頁的團隊工作膠囊：統籌這一輪停下、團隊還有事在進行時，放在工作膠囊的位置
// （跟「后台在跑」同一個位置、同一種外觀，優先於它）。內容照 logic/team_pill.dart 的 [teamPillState]；點了打開面板的概览
// （伺服器沒有面板時打開團隊的任務或驗證，見 `TeamLead.openTeamWork`）。
// - 有人在做或驗證在跑時前面轉圈；只剩「待合入」「开发中」而沒有人在工作時是靜止的圖示，不閃。
// - 「验证未通过」帶危險紅的圖示與文字，「待合入」帶成功綠的勾，不只靠顏色。
// - 批次名稱太長時截斷，後面的階段一直看得到；不換行。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../logic/team_pill.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/ui_scale.dart';

/// 手機的介面縮放（網頁端的 `--u`，跟「后台在跑」膠囊一樣）。
const _u = 13 / 14;

class TeamPill extends StatelessWidget {
  const TeamPill({super.key, required this.state, required this.onTap, this.maxWidth = double.infinity, this.hint});

  final TeamPillState state;
  final VoidCallback onTap;

  /// 膠囊最寬多少（對話區扣掉兩側與「回到最新」的圓鈕，同「后台在跑」）。
  final double maxWidth;

  /// 讀屏念的點了會去哪裡（「打开面板概览」）。
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final style = TapText.sans(12.5 * _u, height: 12.5 * _u * 1.5, weight: FontWeight.w500, color: c.fg2);
    final phase = state.phase;
    // 前面的圖示：未通過優先（其他項目還在跑也一樣），其次是轉圈；靜止時照階段。
    final Widget lead = switch (phase) {
      TeamBatchPhase.failed => TapIconView(TapIcon.circleAlert, size: 14 * k, color: c.destructive),
      _ when state.busy => Spinner(size: 14 * k, color: c.brand),
      TeamBatchPhase.ready => TapIconView(TapIcon.circleCheck, size: 14 * k, color: c.success),
      TeamBatchPhase.interrupted => TapIconView(TapIcon.circleStop, size: 14 * k, color: c.fg2),
      TeamBatchPhase.developing => TapIconView(TapIcon.gitBranch, size: 14 * k, color: c.mutedFg),
      _ => TapIconView(TapIcon.gitMerge, size: 14 * k, color: c.mutedFg),
    };
    final label = hint == null ? state.label : '${state.label}，$hint';
    final detail = Text(
      state.detail,
      key: const ValueKey('team-pill-detail'),
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
      style: phase == TeamBatchPhase.failed ? style.copyWith(color: c.destructive) : style,
    );
    // 階段最寬多少：內容寬（扣掉左右內距、框線、圖示與間距）減掉名稱與「 · 」實際的寬，至少六成。
    double? stageMax;
    if (state.title case final title? when maxWidth.isFinite) {
      final scaler = MediaQuery.textScalerOf(context);
      double width(String text, TextStyle style) {
        final painter = TextPainter(
          text: TextSpan(text: text, style: style),
          textDirection: TextDirection.ltr,
          textScaler: scaler,
        )..layout();
        final width = painter.width;
        painter.dispose();
        return width;
      }

      final content = math.max(0.0, maxWidth - (13 + 16 + 2) * k - (14 + 8) * k);
      final used = width(title, style.copyWith(color: c.fg)) + width(' · ', style);
      stageMax = math.max(content * 0.6, content - used);
    }
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusPill,
      child: Semantics(
        container: true,
        button: true,
        label: label,
        excludeSemantics: true,
        onTap: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          excludeFromSemantics: true,
          child: Container(
            key: const ValueKey('team-pill'),
            constraints: BoxConstraints(maxWidth: maxWidth),
            padding: EdgeInsets.fromLTRB(13 * k, 7 * k, 16 * k, 7 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              border: Border.all(color: c.border, width: k),
              boxShadow: theme.shadows.shadowFloat,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                lead,
                SizedBox(width: 8 * k),
                if (state.title case final title?) ...[
                  // 名稱可以截斷，階段一直看得到。
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: style.copyWith(color: c.fg),
                    ),
                  ),
                  Text(' · ', style: style.copyWith(color: c.mutedFg)),
                ],
                // 沒有批次時整行可以截斷。有名稱時名稱先讓位：階段可以用掉名稱沒用到的寬度，至少六成；再窄（寬 320、
                // 字放大）時兩段都截斷，不溢出。
                if (state.title == null)
                  Flexible(child: detail)
                else if (stageMax case final limit?)
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: limit),
                    child: detail,
                  )
                else
                  detail,
              ],
            ),
          ),
        ),
      ),
    );
  }
}
