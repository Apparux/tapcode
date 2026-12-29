// 會話內輸入卡上方的 Worktree 初始化命令提示橫幅：
// - `setupState == 'untrusted'`：提示此 Worktree 含未授權的初始化命令，支援「查看并允许」打開確認面板或「暂不执行」收起；
// - `setupState == 'failed'`：顯示執行失敗原因，支援一鍵填入輸入框請 CLI 排查或打開環境準備配置。
import 'dart:async' show unawaited;

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/models.dart';
import '../../logic/worktree.dart' show liveWorktree;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import '../worktree_setup_sheet.dart';
import 'inspector_parts.dart' show InspIconButton;

/// 是否應顯示 Worktree 初始化提示橫幅。
bool worktreeSetupNoteShown(Session session, {required bool capabilityEnabled, required bool dismissed}) {
  if (!capabilityEnabled || dismissed) return false;
  final wt = liveWorktree(session);
  if (wt == null) return false;
  return wt.setupState == 'untrusted' || wt.setupState == 'failed';
}

class WorktreeSetupNote extends StatelessWidget {
  const WorktreeSetupNote({
    super.key,
    required this.session,
    required this.api,
    required this.capabilityEnabled,
    required this.dismissed,
    required this.onDismiss,
    this.onRefresh,
    this.onFillComposer,
  });

  final Session session;
  final Api api;
  final bool capabilityEnabled;
  final bool dismissed;
  final VoidCallback onDismiss;
  final VoidCallback? onRefresh;
  final ValueChanged<String>? onFillComposer;

  void _openSetup(BuildContext context) {
    unawaited(
      showWorktreeSetupSheet(
        context,
        api: api,
        projectId: session.projectId,
        sessionId: session.id,
        onChanged: onRefresh,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!worktreeSetupNoteShown(session, capabilityEnabled: capabilityEnabled, dismissed: dismissed)) {
      return const SizedBox.shrink();
    }
    final wt = liveWorktree(session)!;
    final failed = wt.setupState == 'failed';
    final error = (wt.setupError ?? '').trim();
    final c = TapTheme.colorsOf(context);
    const clear = Color(0x00000000);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final touch = UiScale.touchOf(context);
    final accent = failed ? c.destructive : c.brand;
    final style = TapText.sans(
      11.6071,
      height: 17.9911,
      color: c.fg2,
    ).copyWith(leadingDistribution: TextLeadingDistribution.even);

    final buttons = <Widget>[
      if (failed && onFillComposer != null)
        Semantics(
          container: true,
          child: TapTextButton(
            label: '交给它修',
            weight: FontWeight.w600,
            lineHeight: 1.55,
            onPressed: () {
              final detail = error.isEmpty ? '' : '\n\n```text\n$error\n```';
              onFillComposer!('Worktree 初始化命令执行失败，请定位原因并修复：$detail');
            },
          ),
        ),
      Semantics(
        container: true,
        child: TapTextButton(
          label: failed ? '查看配置' : '查看并允许',
          weight: FontWeight.w600,
          lineHeight: 1.55,
          onPressed: () => _openSetup(context),
        ),
      ),
      if (!failed)
        Semantics(
          container: true,
          child: TapTextButton(label: '暂不执行', color: c.mutedFg, lineHeight: 1.55, onPressed: onDismiss),
        )
      else
        TouchHitPad(
          minWidth: touch ? 36 : 0,
          minHeight: touch ? 36 : 0,
          child: InspIconButton(icon: TapIcon.x, label: '关闭初始化失败提示', small: true, onTap: onDismiss),
        ),
    ];

    final lead = failed ? 'Worktree 初始化命令执行失败' : '此 Worktree 包含未授权的初始化命令（tap-code.json）';
    final rest = failed && error.isNotEmpty ? '：$error' : '';

    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        margin: EdgeInsets.only(bottom: (mobile ? 6 : 8) * k),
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
            final stacked = box.maxWidth / k < 480;
            final message = Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2.7857),
                  child: TapIconView(
                    failed ? TapIcon.triangleAlert : TapIcon.shieldQuestion,
                    size: 14 * k,
                    color: accent,
                  ),
                ),
                SizedBox(width: 7 * k),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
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
                    maxLines: failed ? 3 : 2,
                    overflow: TextOverflow.ellipsis,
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
                children: [message, actionRow],
              );
            }
            return Row(
              children: [
                Expanded(child: message),
                SizedBox(width: 10 * k),
                actionRow,
              ],
            );
          },
        ),
      ),
    );
  }
}
