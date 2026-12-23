// 原生平台的二維碼掃描相機（mobile_scanner）；網頁版由 qr_camera_web.dart 替代，避免將 mobile_scanner 編入網頁包。
import 'package:flutter/widgets.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../ui/dark_screen.dart';

Widget buildPlatformCamera(BuildContext context, ValueChanged<String> onCode, ValueChanged<String> onProblem) =>
    MobileScanner(
      onDetect: (capture) {
        for (final barcode in capture.barcodes) {
          final text = barcode.rawValue;
          if (text != null && text.isNotEmpty) onCode(text);
        }
      },
      placeholderBuilder: (_) => const ColoredBox(color: darkBackdrop),
      errorBuilder: (context, error) {
        onProblem(cameraProblem(error.errorCode, error.errorDetails?.message));
        return const ColoredBox(color: darkBackdrop);
      },
    );

/// 相機不能用時給使用者看的說明。
@visibleForTesting
String cameraProblem(MobileScannerErrorCode code, String? detail) => switch (code) {
  MobileScannerErrorCode.permissionDenied => '无法使用相机。请在系统设置中允许 Tap-Code 访问相机。',
  MobileScannerErrorCode.unsupported => '此设备没有可用的相机。',
  _ => detail == null || detail.isEmpty ? '无法打开相机。' : '无法打开相机：$detail',
};
