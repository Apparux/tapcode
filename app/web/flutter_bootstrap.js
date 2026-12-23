{{flutter_js}}
{{flutter_build_config}}

// 後備字型（中文、表情符號）向這台要，不向 fonts.gstatic.com 要：連不上 Google 的網路環境裡，中文會是空白的方框。
// 後端代為下載、存起來（server/src/app_site.rs）。Skwasm 與 CanvasKit 也用頁面自己帶的（build-web.sh 的 --no-web-resources-cdn），
// 路徑與 Wasm 延遲分塊皆帶內容雜湊（由 web_optimize.py 替換）以支援瀏覽器永久快取（immutable）。
const canvasKitBaseUrl = '__TAP_CANVASKIT_BASE_URL__';
const wasmModuleMap = __TAP_WASM_MODULE_MAP__;
const config = {
  fontFallbackBaseUrl: 'fonts/',
  ...(canvasKitBaseUrl.startsWith('canvaskit/') ? { canvasKitBaseUrl } : {}),
  ...(wasmModuleMap && Object.keys(wasmModuleMap).length > 0
    ? {
        wasmDeferredModulesLoader: (modules, register) =>
          Promise.all(
            modules.map((name) => {
              const target = wasmModuleMap[name] || name;
              return fetch(new URL(target, document.baseURI).toString()).then((res) => register(name, res));
            }),
          ),
      }
    : {}),
};
// Flutter 3.50 的瀏覽器文字排版仍是預覽，只在明確要求且瀏覽器具備 API 時切到 CanvasKit。
// 一般入口維持 Skwasm；不支援的瀏覽器也保留既有路徑，不因無法生效的參數改變既有編譯路徑。
const nativeTextRequested = new URLSearchParams(window.location.search).get('browserTextLayout') === '1';
const browser = window.navigator;
const supportsNativeText =
  browser.vendor !== 'Apple Computer, Inc.' &&
  !/firefox/i.test(browser.userAgent) &&
  typeof window.Intl?.v8BreakIterator === 'function' &&
  typeof window.Intl?.Segmenter === 'function' &&
  typeof window.ImageDecoder === 'function' &&
  typeof window.TextCluster === 'function';
if (nativeTextRequested && supportsNativeText) {
  config.renderer = 'canvaskit';
  config.preferWebParagraph = true;
}
_flutter.loader.load({
  config,
});
