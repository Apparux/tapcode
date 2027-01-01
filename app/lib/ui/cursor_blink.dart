// 文字輸入框的游標閃爍策略：集中判斷是否啟用逐格淡入淡出動畫。
// CupertinoTextField 預設啟用 cursorOpacityAnimates，會以動畫控制器持續排程重畫；
// 在無硬體加速的網頁版與桌面／行動平台上，輸入框聚焦即會造成整頁高頻重繪與高 CPU 佔用。
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/widgets.dart';

/// 依執行平台與無障礙設定決定游標是否使用淡入淡出動畫：
/// - 網頁版（不分作業系統）與 Windows、Android、Linux 一律直接亮、滅（每秒最多重畫 2 次）；
/// - 原生 iOS 與 macOS 平常維持系統習慣的淡入淡出，開啟「減少動態效果」或停用動畫時改為直接亮、滅。
bool shouldAnimateCursorOpacity({
  required bool isWeb,
  required TargetPlatform platform,
  required bool reduceMotion,
  required bool disableAnimations,
}) {
  if (isWeb) return false;
  if (platform != TargetPlatform.iOS && platform != TargetPlatform.macOS) {
    return false;
  }
  return !reduceMotion && !disableAnimations;
}

/// 讀取目前平台與 [MediaQuery] 的游標閃爍動畫設定，供全專案 `CupertinoTextField` 統一引用。
bool cursorOpacityAnimatesOf(BuildContext context, {bool isWeb = kIsWeb, TargetPlatform? platform}) {
  final target = platform ?? defaultTargetPlatform;
  if (isWeb || (target != TargetPlatform.iOS && target != TargetPlatform.macOS)) {
    return false;
  }
  final features = WidgetsBinding.instance.platformDispatcher.accessibilityFeatures;
  final disableAnimations = MediaQuery.maybeDisableAnimationsOf(context) ?? features.disableAnimations;
  final reduceMotion = MediaQuery.maybeReduceMotionOf(context) ?? features.reduceMotion;
  return shouldAnimateCursorOpacity(
    isWeb: isWeb,
    platform: target,
    reduceMotion: reduceMotion,
    disableAnimations: disableAnimations,
  );
}
