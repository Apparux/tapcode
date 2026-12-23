// 預覽入口只在所需 API 存在時選擇 CanvasKit，一般入口維持 SDK 自動挑選。
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';

const bootstrap = readFileSync(new URL('../web/flutter_bootstrap.js', import.meta.url), 'utf8')
  .replace('{{flutter_js}}', '')
  .replace('{{flutter_build_config}}', '')
  // 正式建置由 web_optimize.py 注入帶雜湊的分塊表；入口條件測試不載入任何 Wasm 分塊。
  .replace('__TAP_WASM_MODULE_MAP__', '{}');
let count = 0;
function load({ query = '', vendor = 'Google Inc.', userAgent = 'Chrome', missing = [] } = {}) {
  const feature = function () {};
  const window = {
    location: { search: query },
    navigator: { vendor, userAgent },
    Intl: { v8BreakIterator: feature, Segmenter: feature },
    ImageDecoder: feature,
    TextCluster: feature,
  };
  for (const name of missing) {
    const target = name.startsWith('Intl.') ? window.Intl : window;
    delete target[name.split('.').at(-1)];
  }
  let config;
  runInNewContext(bootstrap, {
    window,
    URLSearchParams,
    _flutter: { loader: { load: (options) => { config = options.config; } } },
  });
  assert.equal(config.fontFallbackBaseUrl, 'fonts/');
  count++;
  return JSON.parse(JSON.stringify(config));
}
const normal = { fontFallbackBaseUrl: 'fonts/' };
assert.deepEqual(load(), normal);
assert.deepEqual(load({ query: '?browserTextLayout=0' }), normal);
assert.deepEqual(load({ query: '?browserTextLayout=1' }), {
  ...normal, renderer: 'canvaskit', preferWebParagraph: true,
});
for (const name of ['Intl.v8BreakIterator', 'Intl.Segmenter', 'ImageDecoder', 'TextCluster']) {
  assert.deepEqual(load({ query: '?browserTextLayout=1', missing: [name] }), normal);
}
assert.deepEqual(load({ query: '?browserTextLayout=1', vendor: 'Apple Computer, Inc.', userAgent: 'Safari' }), normal);
assert.deepEqual(load({ query: '?browserTextLayout=1', vendor: '', userAgent: 'Firefox' }), normal);
assert.deepEqual(load({ query: '?unrelated=1' }), normal);
console.log(`瀏覽器文字排版入口 ${count} 項檢查通過`);
