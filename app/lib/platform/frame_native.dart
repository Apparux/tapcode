// 原生的框：webview_flutter（iOS、macOS 是 WKWebView，自己會顯示 PDF：縮放、捲動、翻頁照系統的預設；Android 是系統的
// WebView，不會顯示 PDF）。網頁照回應的 CSP 沙盒（server/src/preview.rs）落在不透明來源；App 的憑據存在鑰匙圈、請求自己帶，
// WebView 拿不到。框裡換網址照上層的決定（FrameHost.onNavigate）。
// 開發伺服器的預覽與 HTML 檔的標注（[FrameSpec.nested]）：後端只讓 iframe 裡打開開發伺服器的預覽（devproxy.rs 的
// `embedded`），標注腳本只跟上一層說話，WebView 先載入一頁只有一個 iframe 的頁面（logic/dev_preview.dart 的
// nestedFramePage），預覽在那個 iframe 裡。那一頁的來源（baseUrl）沒開標注時是預覽的來源（iframe 跟最外層同源，預覽的 cookie
// 一定送得出去）；開了標注時是 Tap-Code 的來源（[FrameSpec.shellOrigin]：標注腳本只跟打開它的 Tap-Code 頁面說話，跟網頁端
// 一樣，預覽跟 Tap-Code 要是同一個網站，cookie 才送得出去）。這一頁只轉 `tap-code:` 開頭的訊息與開了標注時標注腳本的訊息給
// 上層（JavaScript 管道 [nestedFrameChannel]；框裡每一層都叫得到它，上層只認帶著這一頁鑰匙的），上層要送給預覽的經它的
// `__tapPost` 只送給預覽的來源。其他的框不接 JavaScript 管道。
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show EagerGestureRecognizer, OneSequenceGestureRecognizer;
import 'package:flutter/widgets.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../logic/dev_preview.dart' show nestedFrameChannel, nestedFramePage, previewOrigin;
import 'frame_spec.dart';

/// 這台有沒有放網頁的框：WebView 的外掛在啟動時登記（iOS、macOS、Android）；Linux 上（元件測試）沒有。
bool get framesSupported => WebViewPlatform.instance != null;

/// 框裡顯示得了 PDF：WKWebView 自己會畫（網頁端是瀏覽器的 PDF 檢視器）；Android 的 WebView 畫不了。
bool get pdfInFrames => WebViewPlatform.instance is WebKitWebViewPlatform;

/// Flutter 看得到框裡的觸碰：iOS 的平台視圖把觸碰也轉給 Flutter，Android 的平台視圖由 Flutter 先收到觸碰再轉給 WebView；
/// macOS 的滑鼠事件直接送給 WKWebView。
bool get framePointers => defaultTargetPlatform != TargetPlatform.macOS;

/// 在瀏覽器裡跑的網頁版（這一份是原生的）。
const framesInBrowser = false;

/// 框本身，撐滿外層給的大小。換網址時外層要換 key（重新建一個）。
Widget buildFrame(FrameSpec spec) => _NativeFrame(spec: spec);

class _NativeFrame extends StatefulWidget {
  const _NativeFrame({required this.spec});

  final FrameSpec spec;

  @override
  State<_NativeFrame> createState() => _NativeFrameState();
}

/// 不算失敗的錯誤（[frameErrorIgnored]）：WebKit 的換了網址、擋下的導覽打斷了上一個（NSURLErrorCancelled、WebKit 的 102），
/// 外掛自己接手的載入（204）。
const _benign = {-999, 102, 204};

/// 框裡的 [error] 不算失敗，不告訴上層。
/// - iOS、macOS：[_benign]。
/// - Android 的錯誤碼是 WebViewClient 的 ERROR_*（負數：-2 找不到主機、-6 連不上、-8 逾時…），跟 WebKit 的不重疊；擋下的
///   導覽不報錯。被新的載入打斷的那一個萬一有回報，錯誤碼是籠統的 -1（ERROR_UNKNOWN，不允許明文這類真的錯誤也是 -1），只能看
///   說明裡的 net::ERR_ABORTED。
@visibleForTesting
bool frameErrorIgnored(WebResourceError error) =>
    _benign.contains(error.errorCode) ||
    (defaultTargetPlatform == TargetPlatform.android && error.description.contains('net::ERR_ABORTED'));

/// 手機與平板的系統（iOS、Android）：框自己設白底、回報橫向捲到哪裡（[_NativeFrameState.initState]）。
@visibleForTesting
bool get mobileFrame => switch (defaultTargetPlatform) {
  TargetPlatform.iOS || TargetPlatform.android => true,
  _ => false,
};

class _NativeFrameState extends State<_NativeFrame> {
  late final WebViewController _controller;

  /// 回呼一律經 widget 讀：外層重建時換了新的。
  FrameHost get _host => widget.spec.host;

  /// 開發伺服器的預覽：外面那一頁還沒載入。WebView 載入它自己（loadHtmlString）那一次整個框的導覽照常放行，不問上層。
  var _shell = false;

  @override
  void initState() {
    super.initState();
    final webkit = WebViewPlatform.instance is WebKitWebViewPlatform;
    _controller = WebViewController.fromPlatformCreationParams(
      webkit
          ? WebKitWebViewControllerCreationParams(
              // 影片照瀏覽器在頁面裡播，不跳成全螢幕；沒有點擊不能開新視窗（網頁端的 allow-popups 也要點擊；macOS 預設可以）。
              allowsInlineMediaPlayback: true,
              javaScriptCanOpenWindowsAutomatically: false,
            )
          // Android 的 WebView 本來就在頁面裡播影片（按全螢幕沒有反應）。開新視窗關不掉：外掛把 window.open 變成同一個框的
          // 整頁導覽，一樣經 onNavigationRequest 交給上層，照「最近有沒有點擊」決定交給系統或擋下。
          : const PlatformWebViewControllerCreationParams(),
    );
    // 網頁端 SANDBOX 的 allow-scripts。
    _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    _controller.setNavigationDelegate(
      NavigationDelegate(
        onNavigationRequest: (request) {
          if (_shell && request.isMainFrame) {
            _shell = false;
            return NavigationDecision.navigate;
          }
          final url = Uri.tryParse(request.url);
          if (url == null) return NavigationDecision.prevent;
          return _host.onNavigate(url, request.isMainFrame) ? NavigationDecision.navigate : NavigationDecision.prevent;
        },
        onPageFinished: (_) {
          _shell = false;
          if (mounted) _host.onLoad();
        },
        onWebResourceError: (error) {
          if (!mounted || error.isForMainFrame == false || frameErrorIgnored(error)) return;
          _host.onError(error.description);
        },
      ),
    );
    // 網頁端的 allow-modals：alert、confirm、prompt 照上層的對話框。
    _controller.setOnJavaScriptAlertDialog((request) => _host.onAlert(request.message));
    _controller.setOnJavaScriptConfirmDialog((request) => _host.onConfirm(request.message));
    _controller.setOnJavaScriptTextInputDialog(
      // 取消時 WebKit 收到空字串（外掛的接口不能回 null）。
      (request) async => await _host.onPrompt(request.message, request.defaultText ?? '') ?? '',
    );
    if (mobileFrame) {
      // 網頁通常預設白底；深色主題下不讓透明的底透出面板（網頁端 `.preview-frame` 的白底）。Android 的 WebView 也照樣設。
      // macOS 的 WKWebView 自己畫白底，外掛也沒有這個接口。
      _controller.setBackgroundColor(const Color(0xffffffff));
      // 橫向捲到哪裡：還能往左捲時，往右滑收起右側欄讓給網頁（iOS、Android 有；macOS 沒有往右滑收起）。Android 報的是實體
      // 像素、iOS 是邏輯像素，上層只看還能不能往左捲，單位不影響。
      _controller.setOnScrollPositionChange((change) {
        if (mounted) _host.onScroll(change.x);
      });
    }
    unawaited(_load());
  }

  Future<void> _load() async {
    final spec = widget.spec;
    final origin = spec.nested ? previewOrigin('${spec.url}') : null;
    if (origin == null) {
      await _controller.loadRequest(spec.url);
      return;
    }
    _shell = true;
    // 外殼頁轉過來的話只認帶著這一頁鑰匙的（框裡每一層都叫得到管道，見 nestedFramePage）。
    final random = math.Random.secure();
    final key = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    // 預覽登入頁、標注腳本說的話：外面那一頁轉過來（只轉那個 iframe、預覽來源送的），再交給上層。
    await _controller.addJavaScriptChannel(
      nestedFrameChannel,
      onMessageReceived: (message) {
        if (!mounted) return;
        final onMessage = _host.onMessage;
        if (onMessage == null) return;
        try {
          final wrapped = jsonDecode(message.message);
          if (wrapped is! Map || wrapped['key'] != key) return;
          final data = wrapped['data'];
          if (frameMessage(data)) {
            onMessage(Map<String, Object?>.from(data as Map));
          } else if (spec.bridge && bridgeMessage(data)) {
            final copy = Map<String, Object?>.from(data as Map);
            // 截圖：外面那一頁讀成 base64 轉過來，換回位元組。
            final png = copy.remove('png');
            if (png is String) copy['image'] = base64Decode(png);
            onMessage(copy);
          }
        } on FormatException {
          // 讀不懂（框裡的頁面直接叫管道）：不理。
        }
      },
    );
    spec.channel?.attach(_post);
    await _controller.loadHtmlString(
      nestedFramePage(
        spec.url,
        title: spec.title,
        origin: spec.frameOrigin ?? origin,
        key: key,
        sandboxed: spec.sandboxed,
        bridge: spec.bridge,
      ),
      baseUrl: '${spec.shellOrigin ?? origin}/',
    );
  }

  /// 送給預覽的頁面（外面那一頁的 `__tapPost` 只送給預覽的來源）。
  void _post(Map<String, Object?> data) {
    unawaited(
      _controller.runJavaScript('window.__tapPost && window.__tapPost(${jsonEncode(data)});').catchError((_) {}),
    );
  }

  @override
  void dispose() {
    widget.spec.channel?.detach(_post);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => WebViewWidget(
    controller: _controller,
    // 手指一按下就交給框（捲動、縮放、點連結不等外層的手勢判斷）。往右滑收起右側欄是外層的 Listener，照樣看得到。
    gestureRecognizers: {Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new)},
  );
}
