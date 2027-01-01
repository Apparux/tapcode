// 右側欄「文件」的預覽：哪一種檔案怎麼顯示、預覽網址的範圍、框裡要換網址時怎麼做。對應 web/src/Preview.tsx 的 SANDBOX、
// inlineKind、fillsHeight 與 PreviewBody 給 FileCard 的說明。框裡換網址是 App 才有的：網頁端的 iframe 由瀏覽器照沙盒管
// （不能換掉整個 Tap-Code 的頁面，新視窗開在新分頁），App 的 WebView 要自己照同一個意思決定（pages/session/files_panel.dart、
// ui/web_frame.dart）。
import 'dart:convert';

/// 與後端回應標頭相同的沙盒（server/src/preview.rs 的 CSP）：不給 allow-same-origin，預覽的網頁落在不透明來源，讀不到
/// App 存的憑據。網頁版的 iframe 照這個加 sandbox 屬性；原生的 WebView 由回應的 CSP 套上同一個沙盒。
const previewSandbox = 'allow-scripts allow-forms allow-popups allow-modals';

final _html = RegExp(r'\.html?$', caseSensitive: false);
final _pdf = RegExp(r'\.pdf$', caseSensitive: false);

/// 後端給的種類（server/src/preview.rs 的 Kind）能不能在面板裡顯示（網頁端的 inlineKind）：圖、文字一定可以；網頁要這台有
/// 放網頁的框（[frames]：iOS、macOS 的 WKWebView，網頁版的 iframe）；PDF 還要框裡顯示得了 PDF（[pdf]：WKWebView 自己會畫，
/// 網頁版照瀏覽器的 navigator.pdfViewerEnabled）。
bool inlinePreview(String? kind, {required bool frames, required bool pdf}) => switch (kind) {
  'image' || 'text' => true,
  'html' => frames,
  'pdf' => frames && pdf,
  _ => false,
};

/// 放在框裡的種類（網頁、PDF）：撐滿可視高度，由框自己捲動。
bool framedKind(String? kind) => kind == 'html' || kind == 'pdf';

/// 預覽撐不撐滿可視高度（網頁端的 fillsHeight）：換到預覽網址之後照種類；讀取中（[kind] 是 null）先照副檔名判斷，載入後不會
/// 突然拉高。
bool fillsHeight(String path, String? kind, {required bool frames, required bool pdf}) {
  if (kind != null) return framedKind(kind) && inlinePreview(kind, frames: frames, pdf: pdf);
  return (frames && _html.hasMatch(path)) || (frames && pdf && _pdf.hasMatch(path));
}

final _json = RegExp(r'\.json$', caseSensitive: false);

/// 壓成一行的 JSON 排版後再顯示（網頁端 Preview.tsx 的 prettify）：副檔名是 .json、去掉結尾的空白後只有一行、整份讀得懂
/// 才排（縮排 2）；不然照原樣。
String prettifyJson(String name, String text) {
  if (!_json.hasMatch(name) || text.trimRight().contains('\n')) return text;
  try {
    return const JsonEncoder.withIndent('  ').convert(jsonDecode(text));
  } on FormatException {
    return text;
  }
}

/// 上面那一列寫的行數（網頁端 TextView 的 onFacts）：結尾的一個換行不算一行；空的檔案不寫。
String? lineFact(String text) => text.isEmpty ? null : '${text.replaceFirst(RegExp(r'\n$'), '').split('\n').length} 行';

/// 不能在這裡預覽時卡片上的說明（網頁端 PreviewBody 給 FileCard 的）：網頁版的瀏覽器沒有 PDF 檢視器時寫明是瀏覽器的關係
/// （[browser]：在瀏覽器裡跑的網頁版）。
String fileCardNote(String? kind, {required bool browser}) =>
    kind == 'pdf' && browser ? '这个浏览器不能在页面里显示 PDF。' : '这种文件不能在这里预览。';

/// 預覽網址的範圍（`…/preview/<nonce>/`）：網頁可以讀同一個預覽底下旁邊的檔案（server/src/preview.rs：HTML 與 Markdown 的
/// 相對資源），換到這底下的網頁還是同一個預覽。連上的其他伺服器經本機轉過去的網址（`/api/v1/servers/<那台>/api/preview/…`）
/// 一樣；認不出來是 null。
String? previewScope(String path) => RegExp(r'^(.*?/preview/[^/]+/)').firstMatch(path)?.group(1);

/// 框裡要換網址時怎麼做。
enum FrameStep {
  /// 照常在框裡打開：同一個預覽的網頁與旁邊的檔案、同一頁的錨點，頁面裡的小框（iframe）。
  stay,

  /// 不在框裡打開，交給系統的瀏覽器：點了外部連結、新視窗（網頁端的 allow-popups 是開新分頁）。
  outside,

  /// 擋下：頁面自己（沒有點擊）要換到別的網址，或是交不出去的網址。
  block,
}

/// 頁面裡的小框可以載入的協定（照網頁端：沙盒頁面裡的 iframe 照樣能開外部網頁，沙盒跟著套上去）。
const _innerSchemes = {'http', 'https', 'about', 'data', 'blob'};

/// 交給系統打開的協定（其他的像 javascript:、file: 不交出去，見 platform/open_url.dart 的 externalUri）。
const _outerSchemes = {'http', 'https', 'mailto', 'tel'};

/// 框裡要換到 [target] 時怎麼做（網頁端的 iframe 由瀏覽器照沙盒管，App 的 WebView 照同一個意思）。[preview] 是這一次的
/// 預覽網址；[mainFrame] 是整個框要換（不是頁面裡的小框）；[tapped] 是剛在框裡點過（網頁端的新視窗要有點擊才開得了）。
/// - 同一個預覽底下的網址（同一個來源、同一個 nonce）留在框裡。
/// - 頁面裡的小框照網頁端：http、https 這類都可以，沙盒跟著套上去。
/// - 整個框要換到別處：不能導到別的網址，點了的交給系統的瀏覽器，頁面自己跳的擋下。
FrameStep frameStep(Uri target, Uri preview, {required bool mainFrame, required bool tapped}) {
  final scheme = target.scheme.toLowerCase();
  if (_sameScope(target, preview)) return FrameStep.stay;
  if (!mainFrame) return _innerSchemes.contains(scheme) ? FrameStep.stay : FrameStep.block;
  if (!tapped || !_outerSchemes.contains(scheme)) return FrameStep.block;
  // http、https 要有主機（`https:foo` 這類寫錯的不交出去）。
  if ((scheme == 'http' || scheme == 'https') && target.host.isEmpty) return FrameStep.block;
  return FrameStep.outside;
}

/// 看得到框裡觸碰的平台（iOS）：放開手指之後多久內換網址算是點了（連結在放開手指時才換網址）。
const tapWindow = Duration(milliseconds: 1500);

/// 看不到框裡點擊的平台（macOS：滑鼠事件直接送給 WKWebView）把整個框要換的網址當成點了，但交給瀏覽器有上限：兩秒內最多
/// 一次、一分鐘內最多三次，頁面自己一直跳時不會一直打開瀏覽器。[recent] 是之前交出去的時刻（舊的在前）。
bool handOffAllowed(List<DateTime> recent, DateTime now) {
  final minute = [
    for (final at in recent)
      if (now.difference(at) < const Duration(minutes: 1)) at,
  ];
  if (minute.length >= 3) return false;
  return minute.isEmpty || now.difference(minute.last) >= const Duration(seconds: 2);
}

bool _sameScope(Uri target, Uri preview) {
  if (!target.hasScheme || target.scheme.toLowerCase() != preview.scheme.toLowerCase()) return false;
  if (target.host.toLowerCase() != preview.host.toLowerCase() || target.port != preview.port) return false;
  final scope = previewScope(preview.path);
  // 先去掉 `..`：`…/preview/<nonce>/../<別的>/` 不算在同一個預覽底下。
  return scope != null && target.normalizePath().path.startsWith(scope);
}

/// 預覽網址的來源（`https://example.com`）；認不出來是 null。
String? previewOrigin(String url) {
  final parsed = Uri.tryParse(url);
  if (parsed == null || parsed.host.isEmpty || (parsed.scheme != 'http' && parsed.scheme != 'https')) return null;
  return parsed.origin;
}

/// 原生的框裡外面那一頁轉訊息給 App 用的 JavaScript 管道（platform/frame_native.dart）。
const nestedFrameChannel = 'TapFrame';

/// 外殼頁自己登記的觸控監聽（見 [nestedFramePage]）：WebKit 照這三種決定按下、移動、放開要不要交給網頁、等不等網頁回應。
const nestedTouchEvents = ['touchstart', 'touchmove', 'touchend'];

/// 原生的框先載入的那一頁（HTML 檔的標注，見 platform/frame_native.dart）：只有一個撐滿的 iframe 載入預覽網址（[url]）。
/// 框裡的頁面送給外面的訊息（`postMessage`）只收那個 iframe、來源為 [origin]（沙盒裡的網頁是 `null`）送的：開了標注（[bridge]）
/// 時收標注腳本的（`tap` 是 `tap-bridge`；截圖的 Blob 先讀成 base64 放在 `png`、型別放在 `mime`），連同 [key] 一起轉給
/// [nestedFrameChannel]（框裡每一層都叫得到那個管道，上層只認帶著這一頁的 [key] 的；預覽跟這一頁不同源時讀不到它）。
/// `__tapPost` 把 App 要給預覽的訊息只送給預覽的來源（不透明來源只能寫 `*`）；開了標注時 iframe 每次載入完問一次標注腳本在
/// 不在。非被動的觸控監聽讓 iOS WebKit 將 touch 與 pointer 事件交給框裡的標注腳本且允許 `preventDefault`。
String nestedFramePage(
  Uri url, {
  required String title,
  required String origin,
  String key = '',
  bool sandboxed = true,
  bool bridge = false,
}) {
  String attribute(String text) =>
      text.replaceAll('&', '&amp;').replaceAll('"', '&quot;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
  // 放進 <script> 的字串：JSON 編碼，`<` 換成 \u003c，關不掉 script 標籤。
  String script(String text) => jsonEncode(text).replaceAll('<', r'\u003c');
  final from = script(origin);
  final name = attribute(title);
  final frame = sandboxed
      ? 'sandbox="${attribute(previewSandbox)}" referrerpolicy="no-referrer"'
      : 'referrerpolicy="no-referrer"';
  return '<!doctype html><html><head><meta charset="utf-8">'
      '<meta name="viewport" content="width=device-width, initial-scale=1">'
      '<title>$name</title>'
      '<style>html,body{margin:0;height:100%;overflow:hidden;background:#fff}'
      'iframe{display:block;width:100%;height:100%;border:0;background:#fff}</style>'
      '</head><body>'
      '<iframe id="frame" title="$name" src="${attribute('$url')}" $frame></iframe>'
      '<script>(function(){'
      'var frame=document.getElementById("frame"),origin=$from,key=${script(key)},bridge=$bridge,'
      'target=origin==="null"?"*":origin;'
      'function forward(data){var channel=window.$nestedFrameChannel;'
      'if(channel)channel.postMessage(JSON.stringify({key:key,data:data}));}'
      'window.addEventListener("message",function(event){'
      'if(event.source!==frame.contentWindow||event.origin!==origin)return;'
      'var data=event.data;'
      'if(!data||typeof data!=="object")return;'
      'var marks=bridge&&data.tap==="tap-bridge";'
      'if(!marks)return;'
      'if(typeof Blob!=="undefined"&&data.blob instanceof Blob){'
      'var blob=data.blob,reader=new FileReader();'
      'reader.onload=function(){var copy={},name,text=String(reader.result);'
      'for(name in data)if(name!=="blob")copy[name]=data[name];'
      'copy.png=text.slice(text.indexOf(",")+1);copy.mime=blob.type;forward(copy);};'
      'reader.onerror=function(){forward({tap:"tap-bridge",type:"error",message:"截图失败"});};'
      'reader.readAsDataURL(blob);return;}'
      'forward(data);'
      '});'
      'window.__tapPost=function(data){if(frame.contentWindow)frame.contentWindow.postMessage(data,target);};'
      'if(bridge)frame.addEventListener("load",function(){window.__tapPost({tap:"tap-bridge",type:"hello"});});'
      '${jsonEncode(nestedTouchEvents)}.forEach(function(name){'
      'window.addEventListener(name,function(){},{passive:false});});'
      '})();</script>'
      '</body></html>';
}
