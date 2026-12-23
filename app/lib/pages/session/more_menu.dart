// 會話頂欄右上角的「⋯」：更多操作。對應 web/src/SessionView.tsx 頂欄的 DropMenu（label「更多操作」）：
// 新建会话（手機、有對話／終端切換鍵時）、复制终端输出、终端字号、设定目标…、管理会话…、导出对话…、预览开发服务器…、
// 标注这个画面…、会话用量、设置、worktree 的操作，最後隔一條線是「结束会话…」（先確認）。往下展開、靠右。「设定目标…」
// 打開設定目標的面板（goal.dart），「预览开发服务器…」推進下一層列出連接埠（dev_ports.dart），選了打開預覽頁
// （dev_preview.dart）；「标注这个画面…」先收起選單再截圖、打開圖片標注（lib/pages/self_annotate.dart）。
// 「管理会话…」「导出对话…」「会话用量」打開各自的頁面（lib/pages/session_manage.dart、export_sheet.dart、
// session_usage_sheet.dart），「设置」打開設定，worktree 的操作由工作區照「worktree:<哪一種>」打開確認畫面。
import 'package:flutter/widgets.dart';

import '../../api/models.dart' show DevPort;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TouchHitPad;
import '../../ui/drop_menu.dart';
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import 'dev_ports.dart';
import 'topbar.dart' show TopbarButton;

class MoreMenu extends StatelessWidget {
  const MoreMenu({
    super.key,
    required this.running,
    required this.transcript,
    required this.fontSize,
    required this.onFontSize,
    required this.onCopyTerminal,
    this.onReloadTerminal,
    required this.onTerminate,
    required this.onMissing,
    this.chatView = false,
    this.chatFontSize,
    this.onChatFontSize,
    this.onNew,
    this.goal = false,
    this.onGoal,
    this.ports = const [],
    this.onPreview,
    this.worktree,
    this.onManage,
    this.onExport,
    this.onUsage,
    this.onSettings,
    this.onAnnotate,
    this.onUpgradeToTeam,
    this.team,
  });

  /// 當前在對話視圖：置頂對話相關高頻項（管理會話、導出、用量、對話字號、設定），將三項終端操作收折到底部。
  final bool chatView;

  /// 對話正文字號（5–22）與變更回呼；在對話視圖提供 ± 步進控制。
  final int? chatFontSize;
  final ValueChanged<int>? onChatFontSize;

  /// 團隊模式的統籌會話：最上面「团队」「添加成员…」「团队设置与归档…」。
  final ({VoidCallback onTeam, VoidCallback onAddMember, VoidCallback onSettings})? team;

  /// 「升级为团队协作…」：將單會話及其子會話聚合為團隊視圖（非團隊成員會話才提供）。
  final VoidCallback? onUpgradeToTeam;

  /// 「设置」：打開設定（網頁端的 onSettings）；沒給時先提示。
  final VoidCallback? onSettings;

  /// 「标注这个画面…」（CLI 還在跑才有；網頁端的 onSelfAnnotate）：選單收起之後才截圖；沒給時先提示。
  final VoidCallback? onAnnotate;

  /// 「管理会话…」「导出对话…」「会话用量」；沒給時先提示。
  final VoidCallback? onManage;
  final VoidCallback? onExport;
  final VoidCallback? onUsage;

  /// CLI 還在跑（開發伺服器、結束會話才有）。
  final bool running;

  /// 有對話紀錄的 CLI（目標、匯出對話、會話用量才有）。
  final bool transcript;
  final int fontSize;
  final ValueChanged<int> onFontSize;
  final VoidCallback onCopyTerminal;

  /// 強制清空本地終端緩衝並從後端重新拉取完整回放。
  final VoidCallback? onReloadTerminal;

  /// 結束 CLI 程序；丟出錯誤時寫在選單裡。
  final Future<void> Function() onTerminate;
  final ValueChanged<String> onMissing;

  /// 手機上：在同一個專案、用同一個 CLI 新建會話（電腦上在會話欄）。只在頂欄有對話／終端切換鍵時列在這裡；沒有切換鍵時
  /// 「新建会话」在頂欄（topbar.dart 的 [Topbar.onNew]）。
  final VoidCallback? onNew;

  /// 已經設定了目標（寫「修改目标…」）。
  final bool goal;

  /// 打開設定、修改目標的面板；沒給時先提示。
  final VoidCallback? onGoal;

  /// 會話開著的開發伺服器（「预览开发服务器…」那一層列出來）；選了一個交給 [onPreview]，沒給時先提示。
  final List<DevPort> ports;
  final ValueChanged<int>? onPreview;

  /// 會話所在的 worktree（名稱、base），有才列它的操作。
  final ({String name, String base})? worktree;

  @override
  Widget build(BuildContext context) => DropMenu(
    back: '更多',
    anchor: (open, toggle) => TopbarButton(icon: TapIcon.ellipsis, label: '更多操作', onTap: toggle),
    builder: (context, levels) {
      final terminalItems = <Widget>[
        DropItem(icon: TapIcon.copy, label: '复制终端输出', onTap: () => levels.choose(onCopyTerminal)),
        if (onReloadTerminal != null)
          DropItem(icon: TapIcon.refreshCw, label: '强制重载终端', onTap: () => levels.choose(onReloadTerminal!)),
        _FontStepper(label: '终端字号', size: fontSize, onChange: onFontSize),
      ];
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (team case final team?) ...[
            DropItem(icon: TapIcon.messagesSquare, label: '团队任务与成员', onTap: () => levels.choose(team.onTeam)),
            DropItem(icon: TapIcon.user, label: '添加成员…', onTap: () => levels.choose(team.onAddMember)),
            DropItem(icon: TapIcon.slidersHorizontal, label: '团队设置与归档…', onTap: () => levels.choose(team.onSettings)),
          ],
          if (onNew != null) DropItem(icon: TapIcon.squarePen, label: '新建会话', onTap: () => levels.choose(onNew!)),
          if (chatView) ...[
            // 對話態優先序：管理会话 → 导出对话 → 会话用量 → 对话字号 → 设置；終端三項收折於底部。
            DropItem(
              icon: TapIcon.slidersHorizontal,
              label: '管理会话…',
              onTap: () => levels.choose(onManage ?? () => onMissing('管理会话')),
            ),
            if (transcript)
              DropItem(
                icon: TapIcon.fileDown,
                label: '导出对话…',
                onTap: () => levels.choose(onExport ?? () => onMissing('导出对话')),
              ),
            if (transcript)
              DropItem(
                icon: TapIcon.receipt,
                label: '会话用量',
                onTap: () => levels.choose(onUsage ?? () => onMissing('会话用量')),
              ),
            if (chatFontSize != null && onChatFontSize != null)
              _FontStepper(label: '对话字号', size: chatFontSize!, onChange: onChatFontSize!),
            DropItem(
              icon: TapIcon.settings,
              label: '设置',
              onTap: () => levels.choose(onSettings ?? () => onMissing('设置')),
            ),
            if (transcript)
              DropItem(
                icon: TapIcon.target,
                label: goal ? '修改目标…' : '设定目标…',
                onTap: () => levels.choose(onGoal ?? () => onMissing('目标')),
              ),
            if (onUpgradeToTeam != null)
              DropItem(icon: TapIcon.messagesSquare, label: '升级为团队协作…', onTap: () => levels.choose(onUpgradeToTeam!)),
            if (running)
              DropItem(
                icon: TapIcon.appWindow,
                label: '预览开发服务器…',
                chevron: true,
                onTap: () => levels.push(devPortLevel(ports, onPreview ?? (_) => onMissing('预览开发服务器'))),
              ),
            if (running)
              DropItem(
                icon: TapIcon.mousePointerClick,
                label: '标注这个画面…',
                onTap: () => levels.choose(onAnnotate ?? () => onMissing('标注这个画面')),
              ),
          ] else ...[
            ...terminalItems,
            if (transcript)
              DropItem(
                icon: TapIcon.target,
                label: goal ? '修改目标…' : '设定目标…',
                onTap: () => levels.choose(onGoal ?? () => onMissing('目标')),
              ),
            DropItem(
              icon: TapIcon.slidersHorizontal,
              label: '管理会话…',
              onTap: () => levels.choose(onManage ?? () => onMissing('管理会话')),
            ),
            if (onUpgradeToTeam != null)
              DropItem(icon: TapIcon.messagesSquare, label: '升级为团队协作…', onTap: () => levels.choose(onUpgradeToTeam!)),
            if (transcript)
              DropItem(
                icon: TapIcon.fileDown,
                label: '导出对话…',
                onTap: () => levels.choose(onExport ?? () => onMissing('导出对话')),
              ),
            if (running)
              DropItem(
                icon: TapIcon.appWindow,
                label: '预览开发服务器…',
                chevron: true,
                onTap: () => levels.push(devPortLevel(ports, onPreview ?? (_) => onMissing('预览开发服务器'))),
              ),
            if (running)
              DropItem(
                icon: TapIcon.mousePointerClick,
                label: '标注这个画面…',
                // 先收起選單（choose）：截圖時畫面上不會有這個選單（網頁端 closeMenu 之後才開標注）。
                onTap: () => levels.choose(onAnnotate ?? () => onMissing('标注这个画面')),
              ),
            if (transcript)
              DropItem(
                icon: TapIcon.receipt,
                label: '会话用量',
                onTap: () => levels.choose(onUsage ?? () => onMissing('会话用量')),
              ),
            DropItem(
              icon: TapIcon.settings,
              label: '设置',
              onTap: () => levels.choose(onSettings ?? () => onMissing('设置')),
            ),
          ],
          if (worktree case final tree?) ...[
            DropLabel('worktree ${tree.name}'),
            DropItem(
              icon: TapIcon.gitMerge,
              label: '合并回 ${tree.base}…',
              // 工作區照「worktree:<哪一種>」打開確認畫面（lib/pages/worktree_sheets.dart）。
              onTap: () => levels.choose(() => onMissing('worktree:merge')),
            ),
            DropItem(
              icon: TapIcon.refreshCw,
              label: '从 ${tree.base} 同步',
              onTap: () => levels.choose(() => onMissing('worktree:sync')),
            ),
            DropItem(
              icon: TapIcon.folderX,
              label: '删除 worktree…',
              onTap: () => levels.choose(() => onMissing('worktree:remove')),
            ),
          ],
          if (chatView) ...[const _RiskyGap(), _TerminalToolsFold(children: terminalItems)],
          if (running) ...[
            // 危險操作排在最後一列：跟其他項目之間留出空白與分隔線，不標紅，點了先確認。
            const _RiskyGap(),
            DropItem(
              icon: TapIcon.power,
              label: '结束会话…',
              onTap: () => levels.confirm(
                DropConfirm(text: '结束 CLI 进程？进程会立即终止，保留的输出仍可查看。仅关闭页面不会结束会话。', action: '结束进程', run: onTerminate),
              ),
            ),
          ],
        ],
      );
    },
  );
}

/// 對話態收折在底部的三項終端操作（复制终端输出、强制重载终端、终端字号）。
class _TerminalToolsFold extends StatefulWidget {
  const _TerminalToolsFold({required this.children});

  final List<Widget> children;

  @override
  State<_TerminalToolsFold> createState() => _TerminalToolsFoldState();
}

class _TerminalToolsFoldState extends State<_TerminalToolsFold> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = touch ? 1.0 : desktopPx;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          toggled: _open,
          label: _open ? '收起终端操作' : '展开终端操作',
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _open = !_open),
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 36 : 30 * desktopPx),
              padding: EdgeInsets.symmetric(horizontal: 9 * k),
              child: Row(
                spacing: 8 * k,
                children: [
                  TapIconView(TapIcon.squareTerminal, size: 14 * k, color: c.mutedFg),
                  Expanded(
                    child: Text('终端操作', maxLines: 1, style: TapText.sans(11.6, height: 17.0, color: c.mutedFg)),
                  ),
                  TapIconView(_open ? TapIcon.chevronUp : TapIcon.chevronDown, size: 14 * k, color: c.mutedFg),
                ],
              ),
            ),
          ),
        ),
        if (_open)
          Padding(
            padding: EdgeInsets.only(left: 4 * k),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: widget.children,
            ),
          ),
      ],
    );
  }
}

/// 「结束会话…」上面的空白與分隔線（`.menu > .menu-risky::before`）。
class _RiskyGap extends StatelessWidget {
  const _RiskyGap();

  @override
  Widget build(BuildContext context) {
    // 上外距 9 的那一段（線上下各 4、線 1）是網頁端的固定 CSS 像素：滑鼠操作時乘 desktopPx。
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Container(
      height: k,
      margin: EdgeInsets.fromLTRB(7 * k, 3.5 * k, 7 * k, 3.5 * k),
      color: TapTheme.colorsOf(context).border.withValues(alpha: 0.78),
    );
  }
}

/// 字號步進控制（`.menu-stepper`）：對話字號與終端字號共用；觸控時 ± 按鈕達 38px 熱區。
class _FontStepper extends StatelessWidget {
  const _FontStepper({required this.label, required this.size, required this.onChange});

  final String label;
  final int size;
  final ValueChanged<int> onChange;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    // 網頁端的固定 CSS 像素（按鈕、內距、間距、圖示）在滑鼠操作時乘 desktopPx；列高照 --hit（32u）。
    final k = touch ? 1.0 : desktopPx;
    final side = touch ? 38.0 : 26 * k;
    Widget step(TapIcon icon, String actionLabel, int next, bool enabled) => TouchHitPad(
      minWidth: 38,
      minHeight: 38,
      enabled: touch,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: actionLabel,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? () => onChange(next) : null,
          child: Opacity(
            opacity: enabled ? 1 : 0.35,
            child: SizedBox(
              width: side,
              height: side,
              child: Center(
                child: TapIconView(icon, size: (touch ? 15 : 14) * k, color: c.fg2),
              ),
            ),
          ),
        ),
      ),
    );
    return Semantics(
      container: true,
      label: label,
      explicitChildNodes: true,
      child: Container(
        constraints: BoxConstraints(minHeight: touch ? 38 : 30 * desktopPx),
        padding: EdgeInsets.fromLTRB(9 * k, 0, 4 * k, 0),
        child: Row(
          spacing: 8 * k,
          children: [
            TapIconView(TapIcon.aLargeSmall, size: 14 * k, color: c.mutedFg),
            Expanded(
              child: Text(label, maxLines: 1, style: TapText.sans(11.8, height: 17.2, color: c.fg)),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: (touch ? 2 : 3) * k,
              children: [
                step(TapIcon.minus, label == '终端字号' ? '缩小字号' : '缩小$label', size - 1, size > 5),
                SizedBox(
                  width: (touch ? 22 : 20) * k,
                  child: Text(
                    '$size',
                    textAlign: TextAlign.center,
                    style: TapText.mono(11.4, height: 16.4, color: c.fg),
                  ),
                ),
                step(TapIcon.plus, label == '终端字号' ? '放大字号' : '放大$label', size + 1, size < 22),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
