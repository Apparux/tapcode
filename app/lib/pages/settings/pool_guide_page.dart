// 共享資料夾的「使用说明」頁：設定裡經 openLevel 打開；設定之外（新會話的「执行位置」選單）經 showSheet 打開同一頁，手機由右側推入。
// 以圖文結構呈現：總覽圖 → 首次設定 3 步 → 日常 4 步 → 分支對照圖 → 常見提示（側欄記號＋可展開「更多」）。
import 'package:flutter/widgets.dart';

import '../../logic/pool_guide.dart';
import '../../theme/theme.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/sheet.dart' show showSheet;
import '../../ui/ui_scale.dart';
import 'parts.dart';
import 'pool_guide_diagrams.dart';
import 'settings.dart';

/// 打開「使用说明」頁：在設定裡是「共享文件夹」的下一層；在設定之外是面板（手機由右側推入整頁，電腦置中）。
Future<void> openPoolGuide(BuildContext context) {
  if (SplitLevels.of(context) != null || SettingsScope.maybeOf(context) != null) {
    return openLevel(context, title: poolGuideActionLabel, back: '共享文件夹', builder: (_) => const PoolGuidePage());
  }
  return showSheet<void>(context, title: poolGuideSheetTitle, width: 640, builder: (_) => const PoolGuidePage());
}

/// 「使用说明」頁的正文：總覽圖、首次設定、日常步驟、分支對照、常見提示與可展開「更多」。
class PoolGuidePage extends StatefulWidget {
  const PoolGuidePage({super.key});

  @override
  State<PoolGuidePage> createState() => _PoolGuidePageState();
}

class _PoolGuidePageState extends State<PoolGuidePage> {
  var _moreOpen = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final titleStyle = TapText.sans(12.5357, height: 18.0, weight: FontWeight.w600, color: c.fg);
    final bodyStyle = TapText.sans(11.8, height: 17.8, color: c.fg2);
    final labelStyle = TapText.sans(11.8, height: 17.8, weight: FontWeight.w600, color: c.fg);

    final sections = SettingsSections(
      gap: 16,
      children: [
        // 1. 總覽圖（放最上方，回答檔案在哪裡、任務在哪裡執行、何時自行提交）
        const PoolGuideOverviewDiagram(),

        // 2. 首次设置 3 步（與「共享文件夹」空白頁共用小圖）
        SettingsSection(
          title: '首次设置',
          children: [
            for (final step in poolQuickSteps)
              Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 7 * k,
                  children: [
                    Text('${step.number}. ${step.title}', style: titleStyle),
                    PoolQuickStepThumb(kind: step.kind, semantics: step.diagramSemantics),
                    Text(step.detail, style: bodyStyle),
                  ],
                ),
              ),
          ],
        ),

        // 3. 日常步骤（4 步流程圖：选分支 → 发任务 → 写回 → 提交）
        SettingsSection(
          title: '日常步骤',
          children: [Padding(padding: EdgeInsets.all(12 * k), child: const PoolGuideDailyFlowDiagram())],
        ),

        // 4. 分支（兩張對照圖：同分支可寫回 vs 分支不同不可寫回）
        SettingsSection(
          title: '分支',
          children: [Padding(padding: EdgeInsets.all(12 * k), child: const PoolGuideBranchesDiagram())],
        ),

        // 5. 常见提示（用側欄實際記號當圖＋一句「怎么做」；其餘收進可展開的「更多」）
        SettingsSection(
          title: '常见提示',
          children: [
            for (final tip in poolCommonSidebarTips)
              Padding(
                padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 9 * k),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 10 * k,
                  children: [
                    PoolGuideSidebarBadge(label: tip.badge, tone: tip.tone),
                    Expanded(child: Text(tip.detail, style: bodyStyle)),
                  ],
                ),
              ),
            FocusTap(
              onTap: () => setState(() => _moreOpen = !_moreOpen),
              radius: 0,
              unit: k,
              child: Semantics(
                container: true,
                button: true,
                expanded: _moreOpen,
                label: _moreOpen ? '收起更多提示与同步限制' : '展开更多提示与同步限制',
                excludeSemantics: true,
                onTap: () => setState(() => _moreOpen = !_moreOpen),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _moreOpen = !_moreOpen),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: touch ? 44 : 38 * k),
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 8 * k),
                      child: Row(
                        spacing: 6 * k,
                        children: [
                          TapIconView(
                            _moreOpen ? TapIcon.chevronDown : TapIcon.chevronRight,
                            size: 14 * k,
                            color: c.mutedFg,
                          ),
                          Expanded(child: Text('更多', style: labelStyle)),
                          Text(
                            _moreOpen ? '收起' : '其余提示与大小限制',
                            style: TapText.sans(11.1429, height: 16.0, color: c.mutedFg),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (_moreOpen)
              Padding(
                padding: EdgeInsets.fromLTRB(setX * k, 4 * k, setX * k, 12 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 8 * k,
                  children: [
                    for (final tip in poolMoreGuideTips)
                      Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(text: tip.label, style: labelStyle),
                            TextSpan(text: '  ${tip.detail}', style: bodyStyle),
                          ],
                        ),
                      ),
                    for (final note in poolSyncLimitNotes) Text('• $note', style: bodyStyle),
                  ],
                ),
              ),
          ],
        ),
      ],
    );
    return SplitLevels.of(context) == null ? SettingsScroll(child: sections) : sections;
  }
}
