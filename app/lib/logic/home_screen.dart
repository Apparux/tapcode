// 在 iPhone、iPad 的 Safari 裡打開網頁版時，建議添加到主屏幕使用（網頁端 web/src/homeScreen.ts）：全屏顯示，也只有主屏幕 App 收得到
// 通知（iOS 的網頁推送只給主屏幕 App）。已經是主屏幕 App、其他 App 裡的瀏覽器（Chrome、微信…）、電腦都不提示。
// 能不能推送也照網頁端（web/src/push.ts 的 pushUnavailable）判斷。

/// 提示的說明：怎麼添加。iOS 26 起分享在地址欄旁的選單裡（26 是右邊的「⋯」，27 是地址欄左邊的選單鈕），「添加到主屏幕」
/// 可能收在分享面板的「查看更多」裡；較早的版本直接點分享按鈕。
const homeScreenSteps = '在 Safari 地址栏旁的菜单中选择「共享」，再选择「添加到主屏幕」（未显示时点击「查看更多」）；较早的 iOS 直接点击分享按钮。';

/// 為什麼要添加。
const homeScreenReason = '添加到主屏幕后全屏显示，并且可以收到通知。';

final _apple = RegExp('iPhone|iPod');
final _inApp = RegExp(r'CriOS|FxiOS|EdgiOS|OPiOS|GSA/|MicroMessenger|FBAN|FBAV|Instagram|Line/');

/// 這個頁面該不該提示添加到主屏幕。[touchPoints] 用來認出 iPad（iPadOS 的 Safari 自稱 Macintosh）。
bool suggestHomeScreen(String userAgent, {required bool standalone, int touchPoints = 0}) {
  if (standalone) return false;
  final iPhone = _apple.hasMatch(userAgent);
  final iPad = userAgent.contains('iPad') || (userAgent.contains('Macintosh') && touchPoints > 1);
  if (!iPhone && !iPad) return false;
  // 其他 App 裡的瀏覽器沒有 Safari 的「添加到主屏幕」（說明的步驟不對）：只提示 Safari。
  if (_inApp.hasMatch(userAgent)) return false;
  return userAgent.contains('Safari/');
}

/// iPhone、iPad（iPadOS 的 Safari 會自稱 Mac）。
bool appleMobile(String userAgent, {int touchPoints = 0}) =>
    RegExp('iPhone|iPad|iPod').hasMatch(userAgent) || (userAgent.contains('Macintosh') && touchPoints > 1);

/// 這台裝置能不能在頁面關著時推送；不能時傳回一句原因（顯示在設定裡）。[secure] 是安全的來源（HTTPS 或本機），[worker]、
/// [pushManager] 是瀏覽器有沒有 service worker 與推送的接口。
String? pushUnavailableReason({
  required bool secure,
  required bool worker,
  required bool pushManager,
  required bool apple,
  required bool standalone,
}) {
  if (!secure) return '需要 HTTPS 才能在页面关着时推送';
  if (!worker || !pushManager) {
    return apple && !standalone ? 'iPhone 需先添加到主屏幕，从主屏幕打开才能推送' : '此浏览器不支持后台推送';
  }
  return null;
}
