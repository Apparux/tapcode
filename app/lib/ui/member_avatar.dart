// 團隊成員頭像與成員色圓點共用元件：
// - 尺寸 >= 14：圓角方塊（底色＝成員色 16%，深色 24%，混合表面色），內放 CLI 圖示；
// - 尺寸 < 14：不畫擠迫方塊，改顯示 6px 圓點（統籌為品牌色空心圓環，成員為固定色實心圓）。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../logic/member_color.dart';
import '../theme/theme.dart';
import 'agent_icon.dart';

/// 成員頭像啟用圓角方塊的最小尺寸（小於此值改以 6px 成員色圓點呈現，避免擠壞版面）。
const double memberAvatarMinBoxSize = 14.0;

/// 團隊成員共用頭像：以固定成員色（統籌用品牌色）作柔和底色，內含 CLI 圖示。
class MemberAvatar extends StatelessWidget {
  const MemberAvatar({
    super.key,
    required this.agent,
    this.size = 24,
    this.colorIndex,
    this.isLeader = false,
    this.fallbackOrder,
    this.color,
    this.surface,
    this.cliName,
    this.semanticLabel,
  });

  /// CLI 識別碼（例如 `claude`、`codex`、`agy`）；為空字串時改畫成員色圓點。
  final String agent;

  /// 外框尺寸（像素）；小於 [memberAvatarMinBoxSize] 時退化為 6px 成員色圓點。
  final double size;

  /// 後端回傳的固定色號（0–7）；統籌傳 null。
  final int? colorIndex;

  /// 是否為統籌或臨時統籌（固定使用主題品牌色）。
  final bool isLeader;

  /// 舊版執行內核未提供 [colorIndex] 時的順序備援色號。
  final int? fallbackOrder;

  /// 呼叫端已算好成員色時可直接傳入，略過重複查表。
  final Color? color;

  /// 混色用的表面色；省略時採用目前主題的 `colors.surface`。
  final Color? surface;

  /// 傳給 [AgentIcon] 的自訂 CLI 顯示名稱。
  final String? cliName;

  /// 可選無障礙標籤；省略時交由內層 [AgentIcon] 提供或純裝飾。
  final String? semanticLabel;

  Color _resolveColor(TapTheme theme) =>
      color ??
      memberColor(
        colorIndex: colorIndex,
        isLeader: isLeader,
        fallbackOrder: fallbackOrder,
        dark: theme.dark,
        brandColor: theme.colors.brand,
      );

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final resolved = _resolveColor(theme);

    if (size < memberAvatarMinBoxSize || agent.isEmpty) {
      return MemberColorDot(color: resolved, isLeader: isLeader, semanticLabel: semanticLabel);
    }

    final bg = memberAvatarBackground(resolved, surface: surface ?? theme.colors.surface, dark: theme.dark);
    final radius = (size * 0.26).clamp(3.0, 8.0);
    final iconSize = (size * 0.62).clamp(10.0, size - 4.0);
    final box = Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(radius)),
      child: AgentIcon(agent, size: iconSize, name: cliName),
    );
    if (semanticLabel != null && semanticLabel!.isNotEmpty) {
      return Semantics(label: semanticLabel, excludeSemantics: true, child: box);
    }
    return box;
  }
}

/// 6px 成員色圓點：供空間較窄（小於 14px）或名稱前標示成員身分時使用。
/// 統籌（[isLeader]）以品牌色空心圓環呈現（避免與不同主題的品牌色混淆），成員維持固定色實心圓。
class MemberColorDot extends StatelessWidget {
  const MemberColorDot({
    super.key,
    this.size = 6,
    this.colorIndex,
    this.isLeader = false,
    this.fallbackOrder,
    this.color,
    this.semanticLabel,
  });

  final double size;
  final int? colorIndex;
  final bool isLeader;
  final int? fallbackOrder;
  final Color? color;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final resolved =
        color ??
        memberColor(
          colorIndex: colorIndex,
          isLeader: isLeader,
          fallbackOrder: fallbackOrder,
          dark: theme.dark,
          brandColor: theme.colors.brand,
        );
    final stroke = math.max(1.5, size * 0.25);
    final dot = Container(
      width: size,
      height: size,
      decoration: isLeader
          ? BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: resolved, width: stroke),
            )
          : BoxDecoration(color: resolved, shape: BoxShape.circle),
    );
    if (semanticLabel != null && semanticLabel!.isNotEmpty) {
      return Semantics(label: semanticLabel, excludeSemantics: true, child: dot);
    }
    return dot;
  }
}
