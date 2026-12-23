// 放網頁、PDF 的框（右側欄「文件」的預覽、開發伺服器的預覽）跟上層之間的約定：原生（frame_native.dart，WebView）與網頁版
// （frame_web.dart，iframe）照這一份實作，上層（ui/web_frame.dart）決定框裡換網址、腳本的對話框這些事。
import 'package:flutter/foundation.dart';

/// 框要問上層、告訴上層的事（照網頁端 iframe 的沙盒：見 logic/file_preview.dart）。
class FrameHost {
  const FrameHost({
    required this.onLoad,
    required this.onError,
    required this.onNavigate,
    required this.onScroll,
    required this.onAlert,
    required this.onConfirm,
    required this.onPrompt,
    this.onMessage,
  });

  /// 第一次載入完（網頁端 iframe 的 onLoad）。
  final VoidCallback onLoad;

  /// 整個框載入失敗（連不上、憑證不對、網頁的程序結束）：系統給的說明，可能是空的。
  final ValueChanged<String> onError;

  /// 框要換到 [url]（[mainFrame]：整個框，不然是頁面裡的小框）：照常打開時傳回 true；交給瀏覽器、擋下都是 false。網頁版的
  /// iframe 由瀏覽器照沙盒管，不會問。
  final bool Function(Uri url, bool mainFrame) onNavigate;

  /// 框裡的網頁捲到哪裡（橫向）：還能往左捲時，往右滑收起右側欄讓給網頁（只有 iOS 會報）。
  final ValueChanged<double> onScroll;

  /// 網頁的 alert、confirm、prompt（網頁端沙盒的 allow-modals）。
  final Future<void> Function(String message) onAlert;
  final Future<bool> Function(String message) onConfirm;

  /// 取消時傳回 null。
  final Future<String?> Function(String message, String value) onPrompt;

  /// 框裡的頁面對外面說的話（網頁端的 postMessage，只收預覽來源的頁面送的、`type` 是 `tap-code:` 開頭的物件）：開發伺服器
  /// 預覽裡的 Tap-Code 登入頁說「這裡是登入頁」。開了標注（[FrameSpec.bridge]）時另外轉標注腳本說的（`tap` 是 `tap-bridge`
  /// 的物件，見 [bridgeMessage]；截圖的 `blob` 換成位元組 `image` 與型別 `mime`）。沒給時不聽。
  final ValueChanged<Map<String, Object?>>? onMessage;
}

/// 跟框裡的頁面說話（開發伺服器預覽的「用这里的登录」把配對交給預覽裡的登入頁，網頁端的 `contentWindow.postMessage`）：平台的
/// 框建好之後接上，[post] 才送得出去，只送給預覽網址的來源。
class FrameChannel {
  void Function(Map<String, Object?> data)? _send;

  /// 平台的框接上（platform/frame_*.dart 用）；同一個管道後接上的算數（重新載入時換了新的框）。
  void attach(void Function(Map<String, Object?> data) send) => _send = send;

  /// 平台的框拆掉：只拿掉自己接上的那一個（同一個物件的方法每次取出來都相等，但不是同一個物件：用 == 比）。
  void detach(void Function(Map<String, Object?> data) send) {
    if (_send == send) _send = null;
  }

  /// 框接著了沒有（網頁端的 `frame.current?.contentWindow`）。
  bool get attached => _send != null;

  /// 送給框裡的頁面；框還沒建好時傳回 false。
  bool post(Map<String, Object?> data) {
    final send = _send;
    if (send == null) return false;
    send(data);
    return true;
  }
}

/// 一個框：[url] 是預覽網址；[sandboxed] 照網頁端，網頁加 sandbox 屬性、PDF 不加（Chrome 的 PDF 檢視器在 sandbox 的
/// iframe 裡會被擋下，回應的 CSP 沙盒照樣生效）——網頁版的 iframe 與原生外殼頁裡的 iframe 用得到，直接載入的原生 WebView 照
/// 回應的 CSP。
/// [nested]：預覽放在一層 iframe 裡（開發伺服器的預覽：網頁端 DevPreview.tsx 的 iframe；HTML 檔的標注：FileAnnotator.tsx 的
/// iframe）。開發伺服器的預覽後端只讓 iframe 裡打開（devproxy.rs 的 `embedded`，直接在最外層打開回「只能在 Tap-Code 里打开」），
/// 標注腳本只跟打開它的上一層說話：原生的 WebView 先放一頁只有一個 iframe 的外殼頁、預覽在那個 iframe 裡；網頁版本來就是
/// iframe。開發伺服器的預覽不加沙盒，照網頁端給 `allow="clipboard-read; clipboard-write; fullscreen"`；HTML 檔照網頁端加沙盒、
/// 不帶 Referer。
class FrameSpec {
  const FrameSpec({
    required this.url,
    required this.sandboxed,
    required this.title,
    required this.host,
    this.nested = false,
    this.channel,
    this.shellOrigin,
    this.frameOrigin,
    this.bridge = false,
  });

  final Uri url;
  final bool sandboxed;

  /// 框的名稱（網頁端 iframe 的 title：檔名、「开发服务器 5173」）。
  final String title;
  final FrameHost host;
  final bool nested;

  /// 上層要跟框裡的頁面說話時給（見 [FrameChannel]）。
  final FrameChannel? channel;

  /// 原生的外殼頁放在哪個來源（WebView 的 baseUrl）：沒給時是預覽網址的來源（開發伺服器的預覽跟外殼頁同源，cookie 一定送得出
  /// 去）。開了標注時是 Tap-Code 的來源：後端把打開預覽那個請求的 Origin 寫進標注腳本，腳本只跟那個來源的上一層說話
  /// （devproxy.rs 的 `inject_bridge`）；網頁端的上一層就是 Tap-Code 的頁面。網頁版用不到（iframe 就在 App 的頁面裡）。
  final String? shellOrigin;

  /// 框裡的頁面送訊息來的來源、上層送給它的目標：沒給時是預覽網址的來源；沙盒裡的網頁（HTML 檔的標注）是 `null`（不透明
  /// 來源，送給它時目標只能寫 `*`，收的時候照樣只認那個框）。
  final String? frameOrigin;

  /// 轉標注腳本的訊息（見 [FrameHost.onMessage]）；原生的外殼頁在 iframe 每次載入完時問一次標注腳本在不在。
  final bool bridge;
}

/// 標注腳本的訊息都帶這個（bridge/src/tapBridge.ts 的 TAG）。
const bridgeTag = 'tap-bridge';

/// 標注腳本說的話（`tap` 是 [bridgeTag] 的物件）。
bool bridgeMessage(Object? data) => data is Map && data['tap'] == bridgeTag;

/// 開發伺服器的預覽在 iframe 裡打開時，iframe 的 allow 屬性（網頁端 DevPreview.tsx）。
const nestedFrameAllow = 'clipboard-read; clipboard-write; fullscreen';

/// 框裡的頁面送來的訊息只收這種（`type` 是 `tap-code:` 開頭的物件），其他的（頁面自己的套件互相送的）不轉給上層。
bool frameMessage(Object? data) =>
    data is Map && data['type'] is String && (data['type'] as String).startsWith('tap-code:');
