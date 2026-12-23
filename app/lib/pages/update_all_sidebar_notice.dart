// 會話欄底部單槽「全部更新」提示列：沿用 sidebar_notices.dart 的 NoticeFrame／NoticeMain／NoticeButton，
// 在後端支援 capabilities.updateAll 且 supported 為真（或進行中）時取代原單項更新提示。
import 'package:flutter/widgets.dart';

import '../logic/update_all.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/icon.dart';
import '../ui/ui_scale.dart';
import 'sidebar_notices.dart' show NoticeButton, NoticeFrame, NoticeMain;

/// 側欄底部的「全部更新」單槽列。
class UpdateAllSidebarNotice extends StatelessWidget {
  const UpdateAllSidebarNotice({
    super.key,
    required this.view,
    required this.onOpen,
    this.onConfirm,
    this.onReload,
    this.trailingExtra,
  });

  final UpdateAllViewState view;

  /// 點擊文字或「查看」打開「设置 → 版本与更新」。
  final VoidCallback onOpen;

  /// 點擊「全部更新」按鈕：打開「设置 → 版本与更新」並直接展開確認卡／推入確認頁。
  final VoidCallback? onConfirm;

  /// 瀏覽器暫停自動刷新（有未送出內容或上傳中）時點擊「刷新页面」。
  final VoidCallback? onReload;

  /// 單槽隊列附在最右側的 `1/N ▾` 角標。
  final Widget? trailingExtra;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final text = view.sidebarText;
    if (text == null || text.isEmpty) return const SizedBox.shrink();

    switch (view.sidebarKind) {
      case UpdateAllSidebarKind.none:
        return const SizedBox.shrink();
      case UpdateAllSidebarKind.running:
      case UpdateAllSidebarKind.reconnecting:
        return NoticeFrame(
          key: const ValueKey('sidebar-update-all-running'),
          children: [
            Spinner(size: 14 * px, color: c.brand),
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onOpen,
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.6071, height: 16.25, color: c.fg),
                ),
              ),
            ),
            NoticeButton(label: view.sidebarActionLabel ?? '查看', onPressed: onOpen),
            ?trailingExtra,
          ],
        );
      case UpdateAllSidebarKind.failed:
      case UpdateAllSidebarKind.confirmationChanged:
        final isError = view.sidebarKind == UpdateAllSidebarKind.failed;
        return Semantics(
          container: true,
          liveRegion: true,
          child: NoticeFrame(
            key: const ValueKey('sidebar-update-all-alert'),
            main: NoticeMain(
              icon: TapIcon.circleAlert,
              iconColor: isError ? c.destructive : c.warning,
              text: text,
              color: isError ? c.destructive : c.fg,
              hint: '查看更新详情（设置 → 版本与更新）',
              onTap: onOpen,
            ),
            children: [
              NoticeButton(label: view.sidebarActionLabel ?? '查看', onPressed: onOpen),
              ?trailingExtra,
            ],
          ),
        );
      case UpdateAllSidebarKind.promptReload:
        return NoticeFrame(
          key: const ValueKey('sidebar-update-all-reload'),
          main: NoticeMain(
            icon: TapIcon.circleCheck,
            iconColor: c.brand,
            text: text,
            color: c.fg,
            hint: '点击刷新页面以应用新版本',
            onTap: onReload ?? onOpen,
          ),
          children: [
            NoticeButton(label: view.sidebarActionLabel ?? '刷新页面', primary: true, onPressed: onReload ?? onOpen),
            ?trailingExtra,
          ],
        );
      case UpdateAllSidebarKind.available:
        return NoticeFrame(
          key: const ValueKey('sidebar-update-all-available'),
          main: NoticeMain(
            icon: TapIcon.cloudDownload,
            iconColor: c.brand,
            text: text,
            color: c.fg,
            hint: '查看并开始全部更新（设置 → 版本与更新）',
            onTap: onOpen,
          ),
          children: [
            NoticeButton(label: view.sidebarActionLabel ?? '全部更新', primary: true, onPressed: onConfirm ?? onOpen),
            ?trailingExtra,
          ],
        );
    }
  }
}
