// 原生版與測試：沒有網址、沒有瀏覽器的推送與頁面事件（見 page.dart）。
import 'dart:typed_data';

void _none() {}

/// 啟動前的準備（網頁版交出網址的 #）。
void preparePage() {}

/// 頁面看得到（原生版的前景由 App 的生命週期判斷）。
bool get pageVisible => true;

/// 頁面看不看得到變了；傳回停止聽的函式。
void Function() watchPageVisibility(void Function(bool visible) listener) => _none;

void reloadPage() {}

/// 這一份頁面目前部署的建置號（version.json 的 build_number）。
Future<String?> fetchDeployedBuild() async => null;

/// 網址 # 後面那一段（不含 #）。
String get currentFragment => '';

void writeFragment(String fragment, {required bool replace}) {}

/// 網址的 # 變了（上一頁、下一頁、手動改網址）；傳回停止聽的函式。
void Function() watchFragment(void Function(String fragment) listener) => _none;

/// 這個分頁的 sessionStorage。
String? sessionValue(String key) => null;

void setSessionValue(String key, String? value) {}

/// 這個網站的 localStorage（網頁版讀 React 網頁端留下的，見 state/react_handoff.dart）。
String? localValue(String key) => null;

void removeLocalValue(String key) {}

List<String> localKeys() => const [];

String get pageUserAgent => '';

int get pageTouchPoints => 0;

/// 從主屏幕打開（iOS 的 navigator.standalone、display-mode: standalone）。
bool get standalonePage => false;

/// 有沒有瀏覽器的系統通知（Notification）。
bool get notificationsSupported => false;

/// 通知權限：default、granted、denied。
String get notificationPermission => 'denied';

Future<String> requestNotificationPermission() async => 'denied';

/// 頁面關著時能不能推送；不能時傳回原因。
String? pushUnavailable() => '此设备不支持网页推送';

/// 登記只管推送與點通知的 service worker（app/web/sw.js）。
Future<void> registerWorker() async {}

/// 向瀏覽器訂閱推送（綁在後端的公鑰 [key] 上），傳回訂閱的內容（交給後端的那一份）。
Future<Map<String, Object?>> pushSubscribe(Uint8List key) => Future.error(UnsupportedError('push'));

/// 瀏覽器手上的訂閱的收件地址；沒有訂閱時是 null。
Future<String?> pushEndpoint() async => null;

Future<void> pushUnsubscribe() async {}

/// service worker 送來的訊息（`push-renew`、`open`）；傳回停止聽的函式。
void Function() watchWorkerMessages(void Function(Map<String, Object?> data) listener) => _none;

/// 頁面診斷要記的瀏覽器事件（焦點、選取、觸碰、可視視口；不記輸入的內容）。[mark] 記一筆，[touched] 是手指或滑鼠按下頁面，
/// [fingers] 是按在頁面上的手指數變了。傳回停止聽的函式。
void Function() watchPageEvents({
  required void Function(String event, String? detail) mark,
  required void Function() touched,
  required void Function(int count) fingers,
}) => _none;

/// 網頁版在指定畫面範圍內攔截瀏覽器系統右鍵選單（`contextmenu`），改顯示自訂選單；回傳解除登記的函式。
void Function() suppressBrowserContextMenu(bool Function(double clientX, double clientY) hitTest) => _none;
