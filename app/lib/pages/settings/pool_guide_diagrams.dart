// 共享資料夾「使用说明」與空白頁共用的純 Flutter 圖解元件：
// - 全程使用主題色（TapTheme.colorsOf + oklab 混色）與既有元件（TapButton、PoolBranchBadge、TapIconView），無點陣圖與動畫。
// - 圖內元件一律不可點、不進鍵盤與讀屏焦點（_VisualOnly），外層各附一句等同圖意的讀屏說明。
// - 支援窄螢幕（390px 手機）自動上下重排、同列卡片等高，與大字級（TextScaler >= 1.4）不溢出。
import 'package:flutter/widgets.dart';

import '../../logic/pool_guide.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TapButton, mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import 'pool_parts.dart' show PoolBranchBadge;

/// 包裹純展示圖解：禁止點擊與鍵盤聚焦，向讀屏只暴露整張圖的一句話說明。
class _VisualOnly extends StatelessWidget {
  const _VisualOnly({required this.semantics, required this.child});

  final String semantics;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    label: semantics,
    excludeSemantics: true,
    child: Focus(
      canRequestFocus: false,
      descendantsAreFocusable: false,
      descendantsAreTraversable: false,
      child: IgnorePointer(child: child),
    ),
  );
}

Color _tint(Color accent, TapTheme theme, {double light = 0.09, double dark = 0.16}) =>
    mix(accent, theme.dark ? dark : light, theme.colors.panelBg, space: MixSpace.oklab);

Color _borderTint(Color accent, TapTheme theme) =>
    mix(accent, theme.dark ? 0.38 : 0.30, theme.colors.border, space: MixSpace.oklab);

Widget _stepNumberDot(int number, Color accent, TapTheme theme, double k) => Container(
  width: 16 * k,
  height: 16 * k,
  alignment: Alignment.center,
  decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
  child: Text(
    '$number',
    style: TapText.sans(10.5, height: 12.0, weight: FontWeight.w700, color: theme.colors.bg),
  ),
);

/// 與側欄一致的狀態膠囊外觀（供「常见提示」區使用，直接對應側欄實際看到的記號）。
class PoolGuideSidebarBadge extends StatelessWidget {
  const PoolGuideSidebarBadge({super.key, required this.label, required this.tone});

  final String label;
  final PoolSidebarTipTone tone;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final (Color bg, Color fg) = switch (tone) {
      PoolSidebarTipTone.brand => (c.brand.withValues(alpha: 0.14), c.brand),
      PoolSidebarTipTone.warning => (c.warning.withValues(alpha: 0.16), c.warning),
    };
    return Container(
      constraints: BoxConstraints(minHeight: 20 * k),
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2 * k),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      child: Text(
        label,
        style: TapText.sans(11.0, height: 15.5, weight: FontWeight.w600, letterSpacing: noSpacing, color: fg),
      ),
    );
  }
}

/// 1. 總覽圖（最重要的第一張圖）：
/// 左／上「本机」（項目資料夾唯一來源 + 4 检查后自行提交），右／下「远程」（獨立副本 + 2 AI 执行任务并改文件），
/// 中間往右／下「1 同步文件」、往左／上「3 推送并写回」。寬度 < 440 時自動改為上下排列。
class PoolGuideOverviewDiagram extends StatelessWidget {
  const PoolGuideOverviewDiagram({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);

    Widget tag(String text, Color bg, Color fg) => Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      child: Text(
        text,
        style: TapText.sans(10.6786, height: 15.0, weight: FontWeight.w600, color: fg),
      ),
    );

    final localCard = Container(
      padding: EdgeInsets.all(12 * k),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        border: Border.all(color: _borderTint(c.brand, theme), width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        spacing: 8 * k,
        children: [
          Wrap(
            spacing: 6 * k,
            runSpacing: 4 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TapIconView(TapIcon.laptop, size: 15 * k, color: c.brand),
              Text(
                '本机',
                style: TapText.sans(13.0, height: 18.0, weight: FontWeight.w600, color: c.fg),
              ),
              tag('唯一来源', _tint(c.brand, theme, light: 0.12, dark: 0.20), c.brand),
            ],
          ),
          Container(
            width: double.infinity,
            padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 7 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              border: Border.all(color: c.border, width: k),
            ),
            child: Row(
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.folderTree, size: 14 * k, color: c.fg2),
                Expanded(
                  child: Text(
                    '项目文件夹',
                    style: TapText.sans(11.6071, height: 16.5, weight: FontWeight.w500, color: c.fg),
                  ),
                ),
              ],
            ),
          ),
          Container(
            width: double.infinity,
            padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 6 * k),
            decoration: BoxDecoration(
              color: _tint(c.success, theme),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              border: Border.all(color: _borderTint(c.success, theme), width: k),
            ),
            child: Row(
              spacing: 6 * k,
              children: [
                _stepNumberDot(4, c.success, theme, k),
                Expanded(
                  child: Text(
                    '检查后自行提交',
                    style: TapText.sans(11.1429, height: 16.0, weight: FontWeight.w600, color: c.fg),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );

    final remoteCard = Container(
      padding: EdgeInsets.all(12 * k),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        spacing: 8 * k,
        children: [
          Wrap(
            spacing: 6 * k,
            runSpacing: 4 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TapIconView(TapIcon.server, size: 15 * k, color: c.fg2),
              Text(
                '远程',
                style: TapText.sans(13.0, height: 18.0, weight: FontWeight.w600, color: c.fg),
              ),
              tag('独立副本', c.muted, c.mutedFg),
            ],
          ),
          Container(
            width: double.infinity,
            padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 7 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              border: Border.all(color: c.border, width: k),
            ),
            child: Row(
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.folder, size: 14 * k, color: c.mutedFg),
                Expanded(
                  child: Text(
                    '共享副本',
                    style: TapText.sans(11.6071, height: 16.5, weight: FontWeight.w500, color: c.fg),
                  ),
                ),
              ],
            ),
          ),
          Container(
            width: double.infinity,
            padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 6 * k),
            decoration: BoxDecoration(
              color: _tint(c.brand, theme),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              border: Border.all(color: _borderTint(c.brand, theme), width: k),
            ),
            child: Row(
              spacing: 6 * k,
              children: [
                _stepNumberDot(2, c.brand, theme, k),
                Expanded(
                  child: Text(
                    'AI 执行任务并改文件',
                    style: TapText.sans(11.1429, height: 16.0, weight: FontWeight.w600, color: c.fg),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );

    Widget arrowPill({
      required int number,
      required TapIcon icon,
      required String text,
      required Color accent,
      bool iconTrailing = false,
    }) => Container(
      padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 5 * k),
      decoration: BoxDecoration(
        color: _tint(accent, theme, light: 0.11, dark: 0.18),
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
        border: Border.all(color: _borderTint(accent, theme), width: k),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5 * k,
        children: [
          if (!iconTrailing) TapIconView(icon, size: 13 * k, color: accent),
          _stepNumberDot(number, accent, theme, k),
          Flexible(
            child: Text(
              text,
              style: TapText.sans(11.1429, height: 15.5, weight: FontWeight.w600, color: accent),
            ),
          ),
          if (iconTrailing) TapIconView(icon, size: 13 * k, color: accent),
        ],
      ),
    );

    return _VisualOnly(
      semantics: poolOverviewDiagramSemantics,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final vertical = constraints.maxWidth < 440;
          return Container(
            width: double.infinity,
            padding: EdgeInsets.all(12 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              border: Border.all(color: c.border, width: k),
            ),
            child: vertical
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    spacing: 10 * k,
                    children: [
                      localCard,
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8 * k,
                        runSpacing: 6 * k,
                        children: [
                          arrowPill(number: 1, icon: TapIcon.arrowDown, text: '同步文件', accent: c.brand),
                          arrowPill(number: 3, icon: TapIcon.arrowUp, text: '推送并写回', accent: c.success),
                        ],
                      ),
                      remoteCard,
                    ],
                  )
                : IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 10 * k,
                      children: [
                        Expanded(flex: 5, child: localCard),
                        Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 8 * k,
                            children: [
                              arrowPill(
                                number: 1,
                                icon: TapIcon.arrowRight,
                                text: '同步文件',
                                accent: c.brand,
                                iconTrailing: true,
                              ),
                              arrowPill(number: 3, icon: TapIcon.arrowLeft, text: '推送并写回', accent: c.success),
                            ],
                          ),
                        ),
                        Expanded(flex: 5, child: remoteCard),
                      ],
                    ),
                  ),
          );
        },
      ),
    );
  }
}

/// 2. 首次設定 3 步小圖（與「共享文件夹」空白頁共用，畫出畫面上真實按鈕與元件的外觀）。
class PoolQuickStepThumb extends StatelessWidget {
  const PoolQuickStepThumb({super.key, required this.kind, required this.semantics});

  final PoolQuickStepKind kind;
  final String semantics;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);

    Widget content;
    switch (kind) {
      case PoolQuickStepKind.executionLocation:
        content = Wrap(
          spacing: 8 * k,
          runSpacing: 6 * k,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Container(
              padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 5 * k),
              decoration: BoxDecoration(
                color: _tint(c.brand, theme, light: 0.11, dark: 0.18),
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                border: Border.all(color: _borderTint(c.brand, theme), width: k),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5 * k,
                children: [
                  TapIconView(TapIcon.laptop, size: 13 * k, color: c.brand),
                  Flexible(
                    child: Text(
                      '执行位置：本机',
                      style: TapText.sans(11.1429, height: 16.0, weight: FontWeight.w600, color: c.brand),
                    ),
                  ),
                  TapIconView(TapIcon.chevronDown, size: 12 * k, color: c.brand),
                ],
              ),
            ),
            TapIconView(TapIcon.arrowRight, size: 13 * k, color: c.mutedFg),
            Container(
              padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 5 * k),
              decoration: BoxDecoration(
                color: c.panelBg,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                border: Border.all(color: c.border, width: k),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5 * k,
                children: [
                  TapIconView(TapIcon.server, size: 13 * k, color: c.fg2),
                  Text(
                    '远程机器',
                    style: TapText.sans(11.1429, height: 16.0, weight: FontWeight.w500, color: c.fg),
                  ),
                ],
              ),
            ),
          ],
        );
      case PoolQuickStepKind.authorizeFiles:
        content = Wrap(
          spacing: 8 * k,
          runSpacing: 6 * k,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Container(
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
              decoration: BoxDecoration(
                color: c.panelBg,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                border: Border.all(color: c.border, width: k),
              ),
              child: Wrap(
                spacing: 8 * k,
                runSpacing: 4 * k,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4 * k,
                    children: [
                      TapIconView(TapIcon.circleCheck, size: 13 * k, color: c.success),
                      Text('src/', style: TapText.mono(11.0, height: 15.5, color: c.fg)),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4 * k,
                    children: [
                      TapIconView(TapIcon.circleMinus, size: 13 * k, color: c.mutedFg),
                      Text('.env 已排除', style: TapText.mono(10.6786, height: 15.5, color: c.mutedFg)),
                    ],
                  ),
                ],
              ),
            ),
            TapButton(label: '授权并继续', icon: TapIcon.shieldCheck, primary: true, small: true, onPressed: () {}),
          ],
        );
      case PoolQuickStepKind.pushWriteback:
        content = Wrap(
          spacing: 8 * k,
          runSpacing: 6 * k,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 5 * k,
              children: [
                Container(
                  width: 7 * k,
                  height: 7 * k,
                  decoration: BoxDecoration(color: c.brand, shape: BoxShape.circle),
                ),
                Text(
                  '改动未写回本机',
                  style: TapText.sans(11.1429, height: 16.0, weight: FontWeight.w500, color: c.fg2),
                ),
              ],
            ),
            TapButton(label: '推送并写回本机', icon: TapIcon.arrowUpFromLine, primary: true, small: true, onPressed: () {}),
          ],
        );
    }

    return _VisualOnly(
      semantics: semantics,
      child: Container(
        width: double.infinity,
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 9 * k),
        decoration: BoxDecoration(
          color: c.bg,
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          border: Border.all(color: c.border, width: k),
        ),
        child: content,
      ),
    );
  }
}

/// 3. 日常 4 步流程圖：选分支 → 发任务 → 写回 → 提交，清楚標出每步在哪台機器上。
/// 桌面設定寬度橫排一列（等高），中等寬度或大字級自動改 2×2 帶序號與箭頭，手機窄寬直排；無多餘中間外框。
class PoolGuideDailyFlowDiagram extends StatelessWidget {
  const PoolGuideDailyFlowDiagram({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final scaled = MediaQuery.textScalerOf(context).scale(14.0) > 17.5;

    TapIcon iconFor(int number) => switch (number) {
      1 => TapIcon.gitBranch,
      2 => TapIcon.bot,
      3 => TapIcon.arrowUpFromLine,
      _ => TapIcon.gitCommitHorizontal,
    };

    Color accentFor(int number) => switch (number) {
      2 => c.brand,
      3 || 4 => c.success,
      _ => c.fg2,
    };

    Widget stepCard(PoolDailyStep step) {
      final accent = accentFor(step.number);
      final isRemote = step.machine.startsWith('远程');
      final machineBg = isRemote ? _tint(c.brand, theme, light: 0.11, dark: 0.18) : c.muted;
      final machineFg = isRemote ? c.brand : c.mutedFg;
      return Container(
        padding: EdgeInsets.all(9 * k),
        decoration: BoxDecoration(
          color: c.bg,
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          border: Border.all(color: c.border, width: k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          spacing: 5 * k,
          children: [
            Wrap(
              spacing: 4 * k,
              runSpacing: 3 * k,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TapIconView(iconFor(step.number), size: 13 * k, color: accent),
                Text(
                  '${step.number}. ${step.title}',
                  style: TapText.sans(12.0, height: 16.5, weight: FontWeight.w600, color: c.fg),
                ),
              ],
            ),
            Container(
              padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
              decoration: BoxDecoration(color: machineBg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
              child: Text(
                step.machine,
                style: TapText.sans(10.6786, height: 14.5, weight: FontWeight.w600, color: machineFg),
              ),
            ),
            Text(step.detail, style: TapText.sans(11.1429, height: 16.0, color: c.fg2)),
          ],
        ),
      );
    }

    Widget pairRow(PoolDailyStep left, PoolDailyStep right) => IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: stepCard(left)),
          Center(
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 5 * k),
              child: TapIconView(TapIcon.arrowRight, size: 13 * k, color: c.mutedFg),
            ),
          ),
          Expanded(child: stepCard(right)),
        ],
      ),
    );

    return _VisualOnly(
      semantics: poolDailyFlowDiagramSemantics,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w = constraints.maxWidth;
          // 桌面設定頁內容寬度約 480–600px：直接 4 格橫排一列（與配圖一致）；較窄或大字級退為 2×2；手機直排。
          if (!scaled && w >= 450) {
            return IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < poolDailySteps.length; i++) ...[
                    Expanded(child: stepCard(poolDailySteps[i])),
                    if (i < poolDailySteps.length - 1)
                      Center(
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: 3 * k),
                          child: TapIconView(TapIcon.arrowRight, size: 12 * k, color: c.mutedFg),
                        ),
                      ),
                  ],
                ],
              ),
            );
          }
          if (!scaled && w >= 360) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                pairRow(poolDailySteps[0], poolDailySteps[1]),
                Padding(
                  padding: EdgeInsets.symmetric(vertical: 4 * k),
                  child: Center(
                    child: TapIconView(TapIcon.arrowDown, size: 13 * k, color: c.mutedFg),
                  ),
                ),
                pairRow(poolDailySteps[2], poolDailySteps[3]),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < poolDailySteps.length; i++) ...[
                stepCard(poolDailySteps[i]),
                if (i < poolDailySteps.length - 1)
                  Padding(
                    padding: EdgeInsets.symmetric(vertical: 4 * k),
                    child: Center(
                      child: TapIconView(TapIcon.arrowDown, size: 13 * k, color: c.mutedFg),
                    ),
                  ),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// 4. 分支兩張對照圖：同分支（可写回）與分支不同（不可写回 + 分行標明「本机：切换本机分支」與「远程：切换到 feature」）。
/// 桌面並排等高、手機上下堆疊，不加多餘中間外框。
class PoolGuideBranchesDiagram extends StatelessWidget {
  const PoolGuideBranchesDiagram({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);

    Widget endpoint(String who, String branch) => Container(
      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5 * k,
        children: [
          Text(
            who,
            style: TapText.sans(10.6786, height: 15.0, weight: FontWeight.w600, color: c.mutedFg),
          ),
          PoolBranchBadge(branch: branch, versioned: true),
        ],
      ),
    );

    Widget actionLine(String side, String label) => Wrap(
      spacing: 6 * k,
      runSpacing: 4 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          '$side：',
          style: TapText.sans(11.1429, height: 16.0, weight: FontWeight.w600, color: c.fg2),
        ),
        TapButton(label: label, icon: TapIcon.gitBranch, small: true, onPressed: () {}),
      ],
    );

    final sameBranchCard = Container(
      padding: EdgeInsets.all(11 * k),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: _borderTint(c.success, theme), width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        spacing: 8 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              TapIconView(TapIcon.circleCheck, size: 14 * k, color: c.success),
              Expanded(
                child: Text(
                  '同一分支 · 可写回',
                  style: TapText.sans(12.2, height: 17.5, weight: FontWeight.w600, color: c.success),
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 6 * k,
            runSpacing: 6 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              endpoint('本机', 'main'),
              TapIconView(TapIcon.arrowLeft, size: 13 * k, color: c.success),
              endpoint('远程', 'main'),
            ],
          ),
          Text('两边在同一分支，远程改动可直接推送并写回本机。', style: TapText.sans(11.1429, height: 16.5, color: c.fg2)),
        ],
      ),
    );

    final diffBranchCard = Container(
      padding: EdgeInsets.all(11 * k),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: _borderTint(c.warning, theme), width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        spacing: 8 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              TapIconView(TapIcon.triangleAlert, size: 14 * k, color: c.warning),
              Expanded(
                child: Text(
                  '分支不同 · 不可写回',
                  style: TapText.sans(12.2, height: 17.5, weight: FontWeight.w600, color: c.warning),
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 6 * k,
            runSpacing: 6 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              endpoint('本机', 'feature'),
              TapIconView(TapIcon.circleX, size: 13 * k, color: c.warning),
              endpoint('远程', 'main'),
            ],
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            spacing: 6 * k,
            children: [actionLine('本机', '切换本机分支'), actionLine('远程', '切换到 feature')],
          ),
          Text('本机切分支后远程不自动跟随，在同步状态中切换任一端即可。', style: TapText.sans(11.1429, height: 16.5, color: c.fg2)),
        ],
      ),
    );

    return _VisualOnly(
      semantics: poolBranchesDiagramSemantics,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final sideBySide = constraints.maxWidth >= 450;
          if (sideBySide) {
            return IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 10 * k,
                children: [
                  Expanded(child: sameBranchCard),
                  Expanded(child: diffBranchCard),
                ],
              ),
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            spacing: 10 * k,
            children: [sameBranchCard, diffBranchCard],
          );
        },
      ),
    );
  }
}
