// 裝置的名稱與種類（連著會話的裝置、「设备与登录」）。對應 web/src/devices.ts 的 describeAgent 與
// web/src/SessionDevices.tsx 的 deviceSummary、rank。
import '../api/stream.dart' show SessionDevice;

/// 照 User-Agent 認出是什麼裝置、哪個瀏覽器，與它是手機、平板還是電腦。
({String device, String browser, String kind}) describeAgent(String? agent) {
  final ua = agent ?? '';
  bool has(String pattern) => RegExp(pattern).hasMatch(ua);
  final ipad = has('iPad') || (has('Macintosh') && has(r'Mobile/'));
  final device = has('iPhone')
      ? 'iPhone'
      : ipad
      ? 'iPad'
      : has('Android')
      ? 'Android'
      : has('Macintosh|Mac OS X')
      ? 'Mac'
      : RegExp('windows', caseSensitive: false).hasMatch(ua)
      ? 'Windows'
      : has('CrOS')
      ? 'Chromebook'
      : has('Linux')
      ? 'Linux'
      : '未知设备';
  // 只有 AppleWebKit、沒有 Safari 字樣的是 App 內嵌的網頁（macOS 的 Tap-Code 应用、舊版 iOS 的主畫面 App）。
  final browser = has(r'EdgiOS|EdgA?/')
      ? 'Edge'
      : has(r'FxiOS|Firefox/')
      ? 'Firefox'
      : has(r'CriOS|Chrome/')
      ? 'Chrome'
      : has(r'Safari/')
      ? 'Safari'
      : has('AppleWebKit')
      ? 'App'
      : '浏览器';
  final kind = device == 'iPhone' || (device == 'Android' && has('Mobile'))
      ? 'phone'
      : device == 'iPad' || device == 'Android'
      ? 'tablet'
      : 'desktop';
  return (device: device, browser: browser, kind: kind);
}

/// 幾台裝置連著、誰在輸入（狀態列「更多」裡那一列寫的）。
({int machines, String typing}) deviceSummary(List<SessionDevice> devices, String? self) {
  final machines = {for (final item in devices) item.device}.length;
  final holder = devices.where((item) => item.controlling).firstOrNull;
  return (machines: machines, typing: holder == null ? '' : (holder.id == self ? '这个页面正在输入' : '${holder.name} 正在输入'));
}

/// 清單的順序：正在輸入的、這個頁面、其他的；同一級照連上的先後。
List<SessionDevice> sortedDevices(List<SessionDevice> devices, String? self) {
  int rank(SessionDevice item) => item.controlling
      ? 0
      : item.id == self
      ? 1
      : 2;
  final list = [...devices];
  list.sort((a, b) {
    final order = rank(a) - rank(b);
    return order != 0 ? order : a.since.compareTo(b.since);
  });
  return list;
}

/// 訪問凭据的有效期選項（天；`forever` 是永久，web/src/devices.ts 的 VALIDITY）。
const validity = <(String, String)>[('1', '1 天'), ('7', '7 天'), ('30', '30 天'), ('90', '90 天'), ('forever', '永久')];

/// 選項換成天數（永久是 null）。
int? validDays(String value) => value == 'forever' ? null : int.parse(value);

/// 改有效期時先選哪一個：剩下的天數最接近的那一個（永久的是永久；過期的先選 30 天）。
String nearestValidity(int? expiresAt, int now) {
  if (expiresAt == null || expiresAt == 0) return 'forever';
  final left = (expiresAt - now) / 86400000;
  if (left <= 0) return '30';
  for (final (value, _) in validity) {
    if (value != 'forever' && int.parse(value) >= left - 0.5) return value;
  }
  return '90';
}

/// 到期說明：永久有效、还剩几天、已过期。剛建好的 7 天要寫「还剩 7 天」，不是 6 天又幾小時。
String expiryText(int? expiresAt, int now) {
  if (expiresAt == null || expiresAt == 0) return '永久有效';
  final left = expiresAt - now;
  if (left <= 0) return '已过期';
  if (left >= 86400000) return '还剩 ${(left / 86400000).round()} 天';
  final hours = left ~/ 3600000;
  return '还剩 ${hours < 1 ? 1 : hours} 小时';
}

/// 「3小时」→「3小时前」；「刚刚」與日期照舊（DeviceSettings.tsx 的 ago）。
String agoText(String relative) => RegExp(r'[钟时天]$').hasMatch(relative) ? '$relative前' : relative;

/// 日期（DeviceSettings.tsx 的 day，Intl 的 zh-SG）：今年的只寫月日（「11-12」），更早的寫年月日（「2025年11月12日」），
/// 照這台裝置的時區。
String dayText(int at, int now) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  final today = DateTime.fromMillisecondsSinceEpoch(now);
  return date.year == today.year ? '${date.month}-${date.day}' : '${date.year}年${date.month}月${date.day}日';
}
