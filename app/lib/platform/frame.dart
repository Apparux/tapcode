// 放網頁、PDF 的框（右側欄「文件」的預覽）：原生用 WebView（frame_native.dart），網頁版用 iframe（frame_web.dart），由這裡
// 照平台挑一份；上層（ui/web_frame.dart）只經這裡用。
export 'frame_spec.dart';
export 'frame_native.dart' if (dart.library.js_interop) 'frame_web.dart';
