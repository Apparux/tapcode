// 背景 JSON 解碼工作執行緒：原生端使用常駐單一 Isolate 解碼大型 WebSocket 訊框；網頁與 Wasm 端經條件匯入直接解碼。
export 'json_isolate_native.dart' if (dart.library.js_interop) 'json_isolate_web.dart';
