// 自己輸入的連接埠（「预览开发服务器」那一層的「其他端口…」）：搬自 web/src/devPortLevel.tsx 的 ManualPort（輸入框只留
// 數字、最多 5 位；1024 到 65535 才打得開）。測試在 test/logic/dev_ports_test.dart。

/// 輸入框裡只留數字，最多 5 位（`replace(/\D/g, '').slice(0, 5)`）。
String portDigits(String text) {
  final digits = text.replaceAll(RegExp(r'\D'), '');
  return digits.length > 5 ? digits.substring(0, 5) : digits;
}

/// 打得開的連接埠：1024 到 65535 的整數（`Number.isInteger`，空的是 0）；不行時是 null。
int? manualPort(String text) {
  final port = text.isEmpty ? 0 : int.tryParse(text);
  return port != null && port >= 1024 && port <= 65535 ? port : null;
}
