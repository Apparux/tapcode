// 網頁版的框：照網頁端 Preview.tsx 的 Frame 放一個 iframe（HtmlElementView）。網頁加 sandbox 屬性（跟回應的 CSP 一樣），
// PDF 不加（Chrome 的 PDF 檢視器在 sandbox 的 iframe 裡會被擋下；回應的 CSP 沙盒照樣生效，頁面仍在不透明來源）；框裡換
// 網址、新視窗由瀏覽器照沙盒管，不經上層。開發伺服器的預覽（[FrameSpec.nested]、沒有沙盒）照網頁端 DevPreview.tsx 的 iframe：
// 不加沙盒、給 allow；HTML 檔的標注（nested 加沙盒）照 FileAnnotator.tsx 加沙盒、不帶 Referer。iframe 送給頁面的訊息（只收那個
// iframe、預覽來源送的：`tap-code:` 開頭的物件，開了標注時另外收標注腳本的，截圖的 Blob 讀成位元組）交給上層，上層要送給預覽的
// 只送給預覽的來源（沙盒裡的網頁是不透明來源，目標只能寫 `*`）。
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import '../logic/dev_preview.dart' show previewOrigin;
import '../logic/file_preview.dart' show previewSandbox;
import 'frame_spec.dart';

/// 瀏覽器都有 iframe。
const framesSupported = true;

/// 瀏覽器有沒有內建的 PDF 檢視器（網頁端的 pdfInline：Android 版 Chrome 這類沒有，只能另開或下載）。不支援這個屬性的
/// 舊瀏覽器當成有。
bool get pdfInFrames {
  final value = web.window.navigator.getProperty<JSAny?>('pdfViewerEnabled'.toJS);
  return value == null || value.dartify() != false;
}

/// 框裡的觸碰由瀏覽器交給 iframe，Flutter 看不到（往右滑收起在框上不作用，跟網頁端一樣）。
const framePointers = false;

/// 在瀏覽器裡跑的網頁版。
const framesInBrowser = true;

/// 框本身，撐滿外層給的大小。換網址時外層要換 key（重新建一個）。
Widget buildFrame(FrameSpec spec) => _WebFrame(spec: spec);

class _WebFrame extends StatefulWidget {
  const _WebFrame({required this.spec});

  final FrameSpec spec;

  @override
  State<_WebFrame> createState() => _WebFrameState();
}

class _WebFrameState extends State<_WebFrame> {
  web.HTMLIFrameElement? _frame;

  /// 聽頁面收到的訊息（開發伺服器的預覽才聽）；拆掉時拿掉。
  JSFunction? _listener;

  /// 預覽的來源：只收它送的、只送給它（沙盒裡的網頁是 `null`，見 [FrameSpec.frameOrigin]）。
  late final String? _origin = widget.spec.nested
      ? widget.spec.frameOrigin ?? previewOrigin('${widget.spec.url}')
      : null;

  @override
  void dispose() {
    final listener = _listener;
    if (listener != null) web.window.removeEventListener('message', listener);
    widget.spec.channel?.detach(_post);
    super.dispose();
  }

  void _post(Map<String, Object?> data) {
    final target = _frame?.contentWindow;
    final origin = _origin;
    if (target == null || origin == null) return;
    target.postMessage(data.jsify(), (origin == 'null' ? '*' : origin).toJS);
  }

  /// 標注腳本的截圖（`captured` 的 `blob`）讀成位元組再交給上層；其他的照 dartify 轉。
  Future<void> _bridge(JSObject raw) async {
    final onMessage = widget.spec.host.onMessage;
    if (onMessage == null) return;
    final blob = raw.getProperty<JSAny?>('blob'.toJS);
    final keys =
        (web.window.getProperty<JSObject>('Object'.toJS).callMethod<JSArray<JSString>>('keys'.toJS, raw)).toDart;
    final copy = <String, Object?>{
      for (final key in keys)
        if (key.toDart != 'blob') key.toDart: raw.getProperty<JSAny?>(key).dartify(),
    };
    if (blob != null && blob.instanceOfString('Blob')) {
      final file = blob as web.Blob;
      try {
        copy['image'] = (await file.arrayBuffer().toDart).toDart.asUint8List();
        copy['mime'] = file.type;
      } catch (_) {
        copy
          ..clear()
          ..addAll({'tap': bridgeTag, 'type': 'error', 'message': '截图失败'});
      }
    }
    if (mounted) onMessage(copy);
  }

  void _created(Object element) {
    final spec = widget.spec;
    final frame = element as web.HTMLIFrameElement;
    _frame = frame;
    frame.title = spec.title;
    if (spec.sandboxed) frame.setAttribute('sandbox', previewSandbox);
    // 檔案的預覽與 HTML 檔的標注照網頁端 Preview.tsx、FileAnnotator.tsx 不帶 Referer；開發伺服器的預覽照 DevPreview.tsx 只給
    // allow。
    if (spec.nested && !spec.sandboxed) {
      frame.allow = nestedFrameAllow;
    } else {
      frame.referrerPolicy = 'no-referrer';
    }
    frame.style
      ..border = 'none'
      ..width = '100%'
      ..height = '100%'
      ..background = '#fff';
    frame.onload = ((web.Event _) => spec.host.onLoad()).toJS;
    final origin = _origin;
    if (origin != null && spec.host.onMessage != null) {
      final listener = ((web.MessageEvent event) {
        final source = event.source;
        if (source == null || !source.strictEquals(frame.contentWindow).toDart || event.origin != origin) return;
        final raw = event.data;
        if (widget.spec.bridge && raw != null && raw.isA<JSObject>()) {
          final object = raw as JSObject;
          if (object.getProperty<JSAny?>('tap'.toJS).dartify() == bridgeTag) {
            unawaited(_bridge(object));
            return;
          }
        }
        final data = raw.dartify();
        final onMessage = widget.spec.host.onMessage;
        if (mounted && onMessage != null && frameMessage(data)) onMessage(Map<String, Object?>.from(data as Map));
      }).toJS;
      _listener = listener;
      web.window.addEventListener('message', listener);
    }
    spec.channel?.attach(_post);
    frame.src = spec.url.toString();
  }

  @override
  Widget build(BuildContext context) => HtmlElementView.fromTagName(tagName: 'iframe', onElementCreated: _created);
}
