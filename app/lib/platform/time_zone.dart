// 這台裝置的時區（IANA 名稱，例如 Asia/Singapore）：定時任務建立時記下，「每天 9 點」照它算（後端用 jiff 認名稱）。
// 用 flutter_timezone 問系統（iOS、macOS 是 NSTimeZone.localTimeZone，Flutter 網頁版問瀏覽器的 Intl）：
// 問一次記下來（[loadDeviceTimeZone]），之後 [deviceTimeZone] 照它。
// 還沒問到、問不到（沒有這個外掛的平台、元件測試）或問到的不是 IANA 名稱時，照現在的時差寫 Etc/GMT±N（整點的時差才有），
// 再不行寫 UTC。對應 web/src/automations.ts 的 deviceTimeZone。
import 'package:flutter_timezone/flutter_timezone.dart';

/// 問到的系統時區（還沒問、問不到時是 null）。
String? _system;

/// 問系統一次，記下來；傳回 [deviceTimeZone]。
Future<String> loadDeviceTimeZone() async {
  try {
    final info = await FlutterTimezone.getLocalTimezone();
    if (zoneName(info.identifier)) _system = info.identifier;
  } catch (_) {
    // 問不到（沒有外掛、平台丟錯）：照時差寫。
  }
  return deviceTimeZone();
}

/// 這台裝置的時區：問到了照系統的，不然照現在的時差。
String deviceTimeZone() => _system ?? offsetZone(DateTime.now().timeZoneOffset) ?? 'UTC';

/// 是不是 IANA 時區名稱的寫法（「Asia/Singapore」「America/Argentina/Buenos_Aires」「UTC」）；「GMT+0800」這類不是。
bool zoneName(String name) => RegExp(r'^[A-Za-z]+(/[A-Za-z0-9_+\-]+)*$').hasMatch(name);

/// 照現在的時差寫成 IANA 的 Etc/GMT±N（注意符號相反：UTC+8 是 Etc/GMT-8）；不是整點的時差沒有對應的名稱，是 null。
String? offsetZone(Duration offset) {
  if (offset.inMinutes % 60 != 0) return null;
  final hours = offset.inHours;
  if (hours == 0) return 'UTC';
  return hours > 0 ? 'Etc/GMT-$hours' : 'Etc/GMT+${-hours}';
}
