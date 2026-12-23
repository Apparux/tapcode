// 開發伺服器的預覽頁（網頁端 web/src/DevPreview.tsx 的 DevViewer、storage.ts 的 PREVIEW_WIDTH 與 PREVIEW_CHAT、previewLogin.ts）
// 的純邏輯：網址列打的字換成路徑、停靠在對話右邊放不放得下與多寬、框裡換網址怎麼做、預覽裡的登入頁說的話、收掉過期的預覽
// 設備。測試在 test/logic/dev_preview_test.dart（previewLogin.test.ts 的案例一起搬過來，預期值不改）。
import 'dart:convert';
import 'dart:math' as math;

import 'file_preview.dart' show FrameStep, previewSandbox;

/// 停靠在右邊的預覽寬度（CSS 像素，可以拖）：最窄 360、最寬 1400、預設 560（storage.ts 的 PREVIEW_WIDTH）。
const previewWidthMin = 360.0;
const previewWidthMax = 1400.0;
const previewWidthInitial = 560.0;

/// 停靠時對話區至少留這麼寬（PREVIEW_CHAT）：會話區不夠兩者相加就全屏。
const previewChat = 420.0;

/// 預覽比這個窄（手機、停靠得窄）時，上面一列只留返回與路徑，其餘收進「···」（DevPreview.tsx 的 COMPACT_BAR）。
const previewCompactBar = 480.0;

/// 存著的停靠寬度照範圍夾住、取整數；沒存過是預設（storage.ts 的 clampWidth）。
double previewWidthOf(double? saved) =>
    (saved ?? previewWidthInitial).clamp(previewWidthMin, previewWidthMax).roundToDouble();

/// 會話區（扣掉並排的右側欄，CSS 像素）放得下停靠的預覽：至少最窄的預覽加上對話留的寬度（DevViewer 的 canDock）。
bool previewDockable(double room) => room >= previewWidthMin + previewChat;

/// 停靠時實際的寬度：想要的寬度，但對話區至少留 [previewChat]（devPreview.css 的 `min(var(--dock-w), calc(100% - 420px))`）。
double previewDockWidth(double width, double room) => math.min(width, room - previewChat);

/// 拖動停靠寬度的範圍（ResizeHandle 的 min、max）：最寬到對話區只剩 [previewChat]。
({double min, double max}) previewDockRange(double room) =>
    (min: previewWidthMin, max: math.max(previewWidthMin, room - previewChat));

/// 網址列裡打的換成要打開的路徑（DevPreview.tsx 的 typedPath）：完整網址（同一個預覽的來源，或還不知道來源時）取路徑、查詢與
/// 錨點，不是 / 開頭的補上；空的是首頁。[origin] 是預覽的來源（`https://preview-5173.example.com`）。
String typedPath(String text, String? origin) {
  final value = text.trim();
  if (value.isEmpty) return '/';
  if (RegExp(r'^https?://', caseSensitive: false).hasMatch(value)) {
    final parsed = Uri.tryParse(value);
    if (parsed == null || parsed.host.isEmpty) return '/';
    if (origin == null || parsed.origin == origin) {
      final path = parsed.path.isEmpty ? '/' : parsed.path;
      final query = parsed.query.isEmpty ? '' : '?${parsed.query}';
      final fragment = parsed.fragment.isEmpty ? '' : '#${parsed.fragment}';
      return '$path$query$fragment';
    }
  }
  return value.startsWith('/') ? value : '/$value';
}

/// 網址的路徑、查詢與錨點（網址列寫的、重新加载回到的那一頁；DevPreview.tsx 的 pathOf：標注腳本回報的網址）；讀不懂是 `/`。
String previewPathOf(String url) {
  final parsed = Uri.tryParse(url);
  if (parsed == null || !parsed.hasScheme) return '/';
  final path = parsed.path.isEmpty ? '/' : parsed.path;
  final query = parsed.query.isEmpty ? '' : '?${parsed.query}';
  final fragment = parsed.fragment.isEmpty ? '' : '#${parsed.fragment}';
  return '$path$query$fragment';
}

/// 預覽網址的來源（`https://preview-5173.example.com`；網頁端的 `new URL(next.url).origin`）；認不出來是 null。
String? previewOrigin(String url) {
  final parsed = Uri.tryParse(url);
  if (parsed == null || parsed.host.isEmpty || (parsed.scheme != 'http' && parsed.scheme != 'https')) return null;
  return parsed.origin;
}

/// 主機名稱與連接埠（網址列淡色的那一段：`preview-5173.example.com`，網頁端的 `new URL(origin).host`）。
String previewHost(String origin) {
  final parsed = Uri.parse(origin);
  return parsed.hasPort ? '${parsed.host}:${parsed.port}' : parsed.host;
}

/// 原生的框裡外面那一頁轉訊息給 App 用的 JavaScript 管道（platform/frame_native.dart）。
const nestedFrameChannel = 'TapFrame';

/// 原生的框先載入的那一頁（platform/frame_native.dart；網頁端的預覽本來就是 Tap-Code 頁面裡的 iframe）：只有一個撐滿的
/// iframe 載入預覽網址（[url]，開發伺服器的是帶票的）。框裡的頁面送給外面的訊息（`postMessage`）只收那個 iframe、預覽來源
/// （[origin]；沙盒裡的網頁是 `null`）送的：`type` 是 `tap-code:` 開頭的物件，開了標注（[bridge]）時另外收標注腳本的
/// （`tap` 是 `tap-bridge`；截圖的 Blob 先讀成 base64 放在 `png`、型別放在 `mime`），連同 [key] 一起轉給
/// [nestedFrameChannel]（框裡每一層都叫得到那個管道，上層只認帶著這一頁的 [key] 的；預覽跟這一頁不同源時讀不到它）。
/// `__tapPost` 把 App 要給預覽的訊息只送給預覽的來源（不透明來源只能寫 `*`）；開了標注時 iframe 每次載入完問一次標注腳本在
/// 不在（網頁端 iframe 的 onLoad）。[sandboxed]：HTML 檔的標注，iframe 照網頁端 FileAnnotator.tsx 加沙盒、不帶 Referer；
/// 不然照 DevPreview.tsx 給 allow。
/// 這一頁自己登記空的、非被動的觸控監聽（[nestedTouchEvents]）：iOS 的 WebKit 只照最外層頁面登記的觸控監聽決定要不要把觸控
/// 交給網頁，框裡的頁面登記的不算；這一頁沒有監聽時，框裡的頁面收不到 touch 與 pointer 事件，只剩點按可點的元素時合成的
/// click（若不補上，iOS 上標注無法選框或手繪）。非被動的監聽讓框裡收到的觸控可以 preventDefault
/// （標注腳本拖動時擋住捲動；被動的監聽交過去的觸控不能取消）。
String nestedFramePage(
  Uri url, {
  required String title,
  required String origin,
  String key = '',
  bool sandboxed = false,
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
      : 'allow="clipboard-read; clipboard-write; fullscreen"';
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
      'var login=typeof data.type==="string"&&data.type.indexOf("tap-code:")===0;'
      'var marks=bridge&&data.tap==="tap-bridge";'
      'if(!login&&!marks)return;'
      'if(marks&&typeof Blob!=="undefined"&&data.blob instanceof Blob){'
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

/// 外殼頁自己登記的觸控監聽（見 [nestedFramePage]）：WebKit 照這三種決定按下、移動、放開要不要交給網頁、等不等網頁回應。
const nestedTouchEvents = ['touchstart', 'touchmove', 'touchend'];

/// 頁面裡的小框可以載入的協定（跟 file_preview.dart 一樣）。
const _innerSchemes = {'http', 'https', 'about', 'data', 'blob'};

/// 交給系統打開的協定。
const _outerSchemes = {'http', 'https', 'mailto', 'tel'};

/// 開發伺服器的預覽裡要換到 [target] 時怎麼做（原生的框，見 ui/web_frame.dart）。網頁端的預覽是一個沒有沙盒的 iframe，後端只讓
/// 框裡打開（devproxy.rs 的 `embedded`）；App 的 WebView 裡也先放一層 iframe（platform/frame_native.dart），預覽的頁面在那一層，
/// [mainFrame] 是外面那一層（頁面要換掉整個框，網頁端是換掉整個 Tap-Code 的頁面）。[preview] 是帶票的預覽網址。
/// - 框裡（預覽那一層與它裡面的小框）照網頁端的 iframe：http、https 這類都在框裡換，不管是不是同一個預覽。
/// - 要換掉外面那一層：同一個預覽的頁面在最外層會被後端擋下（「只能在 Tap-Code 里打开」），擋掉；別的網址點了的交給系統的
///   瀏覽器（新視窗也從這裡來），頁面自己跳的擋下。
FrameStep devFrameStep(Uri target, Uri preview, {required bool mainFrame, required bool tapped}) {
  final scheme = target.scheme.toLowerCase();
  if (!mainFrame) return _innerSchemes.contains(scheme) ? FrameStep.stay : FrameStep.block;
  if (_sameOrigin(target, preview)) return FrameStep.block;
  if (!tapped || !_outerSchemes.contains(scheme)) return FrameStep.block;
  if ((scheme == 'http' || scheme == 'https') && target.host.isEmpty) return FrameStep.block;
  return FrameStep.outside;
}

bool _sameOrigin(Uri a, Uri b) =>
    a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
    a.host.toLowerCase() == b.host.toLowerCase() &&
    a.port == b.port;

/// 預覽裡的登入頁跟外面說的（previewLogin.ts 的 LOGIN_PAGE）：「這裡是 Tap-Code 的登入頁」與「不在了」。
const previewLoginPage = 'tap-code:login-page';

/// 外面交給預覽裡的登入頁的配對（PAIR_INTO）：配對碼與這次認領用的鑰匙，只送給預覽的來源。
const previewPairInto = 'tap-code:pair';

/// 預覽裡的登入頁說的：true 是在、false 是不在了；不是它說的是 null（previewLogin.ts 的 loginPageSignal）。
bool? loginPageSignal(Object? data) {
  if (data is! Map) return null;
  final here = data['here'];
  return data['type'] == previewLoginPage && here is bool ? here : null;
}

/// 交給預覽裡的登入頁的訊息。
Map<String, Object?> pairIntoMessage(String code, String secret) => {
  'type': previewPairInto,
  'code': code,
  'secret': secret,
};

/// 預覽得到的設備幾天後要重新登入（PreviewLogin.tsx 的 VALID_DAYS）。
const previewLoginDays = 7;

/// 預覽得到的設備的名稱（「开发预览 :5173」）。
String previewDeviceName(int port) => '开发预览 :$port';

/// 這個連接埠以前給預覽登入、已經過期的那幾把（同一個名稱、不是剛發的這把）：換了新的之後收掉，「设备与登录」裡不越積越多。
/// 還沒過期的不動（可能是另一台裝置的預覽在用）；永久的也不動（previewLogin.ts 的 staleLogins）。
List<T> staleLogins<T>(
  List<T> tokens,
  String name,
  String keep, {
  required int now,
  required String Function(T) id,
  required String Function(T) label,
  required int? Function(T) expiresAt,
}) => [
  for (final item in tokens)
    if (label(item) == name && id(item) != keep && (expiresAt(item) ?? 0) != 0 && expiresAt(item)! <= now) item,
];
