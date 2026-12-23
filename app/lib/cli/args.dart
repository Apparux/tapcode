// 處理 CLI 啟動參數的小工具（各 CLI 的適配器共用）：恢復時留下哪些、順便問時拿掉權限相關的。對應 web/src/cli/args.ts
// 的 keptArgs、stripArgs。
import 'dart:math';

/// 拿掉幾種旗標：[flags] 不帶值、[valued] 帶一個值；[config] 是 `-c`／`--config` 設定裡要拿掉的（例如 Codex 的沙盒
/// 與審批）。
List<String> stripArgs(List<String> args, Set<String> valued, Set<String> flags, [RegExp? config]) {
  final kept = <String>[];
  for (var index = 0; index < args.length; index++) {
    final arg = args[index];
    final equals = arg.indexOf('=');
    final inline = arg.startsWith('--') && equals >= 0;
    final flag = inline ? arg.substring(0, equals) : arg;
    if (flags.contains(flag)) continue;
    if (valued.contains(flag)) {
      if (!inline) index++;
      continue;
    }
    if (config != null && (flag == '-c' || flag == '--config')) {
      final value = inline ? arg.substring(equals + 1) : (index + 1 < args.length ? args[index + 1] : '');
      if (config.hasMatch(value)) {
        if (!inline) index++;
        continue;
      }
    }
    kept.add(arg);
  }
  return kept;
}

/// 隨機的 UUID（第 4 版；網頁端的 `crypto.randomUUID()`）。[random] 是測試用的。
String randomUuid([Random? random]) {
  final source = random ?? Random.secure();
  final bytes = [for (var index = 0; index < 16; index++) source.nextInt(256)];
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')].join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

/// 原本啟動時帶的參數裡，恢復時照樣要的：去掉 `--` 之後的提示詞，以及 [drop] 裡等一下要換成最新值、或後端自己加的
/// 旗標。[valued] 是後面跟著一個值的旗標（值跟著一起留下或拿掉）。
List<String> keptArgs(List<String> args, Set<String> valued, bool Function(String flag, String? value) drop) {
  final kept = <String>[];
  for (var index = 0; index < args.length; index++) {
    final arg = args[index];
    if (arg == '--') break;
    final equals = arg.indexOf('=');
    final inline = arg.startsWith('--') && equals >= 0;
    final flag = inline ? arg.substring(0, equals) : arg;
    final takes = valued.contains(flag) && !inline;
    final value = inline ? arg.substring(equals + 1) : (takes && index + 1 < args.length ? args[index + 1] : null);
    if (takes) index++;
    if (drop(flag, value)) continue;
    kept.add(arg);
    if (takes && value != null) kept.add(value);
  }
  return kept;
}
