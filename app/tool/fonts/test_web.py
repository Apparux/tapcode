"""網頁不預載原生大字型；西文全量無損壓縮，中文四字重精簡為介面與高頻核心 WOFF2 且保留完整逐字形筆畫提示。"""
import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from fontTools.ttLib import TTFont

from web_fonts import ROOT, LATIN, CJK, ui_code_chars
from web_optimize import EXPECTED_WASM_ALLOW_LIST, inject_preloads, verify_flutter_loader_contract
from web_profile import manifest


class WebFontsTest(unittest.TestCase):
    def test_profile(self):
        source = (Path(__file__).resolve().parents[2] / 'pubspec.yaml').read_text()
        web = manifest(source)
        self.assertNotIn('    - assets/fonts/extra/', web)
        self.assertNotIn('.otf', web)
        self.assertNotIn('.ttf', web)
        self.assertNotIn('NotoSansSC-variable', web)
        assets = re.findall(r'asset: (.+\.woff2)', web)
        self.assertEqual(len(set(assets)), 9)
        self.assertIn('family: Roboto\n      fonts:\n        - asset: assets/fonts/web/NotoSansSC-400.woff2', web)
        self.assertIn('cupertino_icons:', web)
        self.assertIn('weight: 500', web)
        self.assertIn('weight: 600', web)
        self.assertIn('weight: 700', web)
        self.assertEqual(source, (Path(__file__).resolve().parents[2] / 'pubspec.yaml').read_text())

    def test_latin_lossless(self):
        for filename in LATIN:
            with self.subTest(font=filename):
                original = TTFont(ROOT / filename)
                compressed = TTFont(ROOT / 'web' / (Path(filename).stem + '.woff2'))
                self.assertEqual(original.getBestCmap(), compressed.getBestCmap())
                self.assertEqual(original['hmtx'].metrics, compressed['hmtx'].metrics)
                self.assertEqual(original['OS/2'].usWeightClass, compressed['OS/2'].usWeightClass)
                for table in ['hhea', 'OS/2', 'cvt ', 'fpgm', 'prep', 'fvar']:
                    if table in original:
                        self.assertEqual(original.getTableData(table), compressed.getTableData(table), table)
                original.close()
                compressed.close()

    def test_cjk_subset_budget_and_glyph_hints(self):
        # 400、500、700 必須保留 CFF1 逐字形 hstem/vstem/hintmask 與真實 StdHW/StdVW，不能退化回無逐字形提示的 CFF2；
        # 同時四個字重合計體積控制在 1.8 MB 以內，避免首屏下載十幾 MB。
        self.assertFalse((ROOT / 'web/NotoSansSC-variable.woff2').exists())
        required = ui_code_chars()
        total_bytes = 0
        for filename in CJK:
            path = ROOT / 'web' / (Path(filename).stem + '.woff2')
            total_bytes += path.stat().st_size
            original = TTFont(ROOT / filename)
            font = TTFont(path)
            orig_cmap = original.getBestCmap()
            web_cmap = font.getBestCmap()
            # 原生字型裡有的每個介面字元都必須保留在網頁核心子集中。
            expected_ui = required & set(orig_cmap.keys())
            self.assertTrue(expected_ui.issubset(web_cmap.keys()), f'{path.name} 缺少介面字元')
            # 保留字元的字寬與垂直度量與原生完全一致。
            self.assertEqual(original['OS/2'].usWeightClass, font['OS/2'].usWeightClass)
            self.assertEqual(original['hhea'].ascent, font['hhea'].ascent)
            self.assertEqual(original['hhea'].descent, font['hhea'].descent)
            for ch in '复制全选中文永工作了':
                self.assertEqual(
                    original['hmtx'][orig_cmap[ord(ch)]],
                    font['hmtx'][web_cmap[ord(ch)]],
                    f'{path.name} 字元 {ch} 字寬不符',
                )
            if filename.endswith('.otf'):
                self.assertIn('CFF ', font)
                top = font['CFF '].cff.topDictIndex[0]
                cs = top.CharStrings
                for char in '工作了永':
                    charstr = cs[web_cmap[ord(char)]]
                    charstr.decompile()
                    hints = [op for op in charstr.program if isinstance(op, str) and ('stem' in op or 'hint' in op)]
                    self.assertTrue(hints, f'{path.name} 字形 {char} 缺少筆畫提示指令')
                priv = top.FDArray[0].Private
                self.assertGreater(getattr(priv, 'StdHW', 0), 50)
                self.assertGreater(getattr(priv, 'StdVW', 0), 50)
            else:
                self.assertEqual(font['OS/2'].usWeightClass, 600)
                self.assertIn('prep', font)
            original.close()
            font.close()
        self.assertLess(total_bytes, 1_800_000, f'網頁中文字型總計過大：{total_bytes} bytes')


_SAMPLE_FLUTTER_JS = (
    '(()=>{var T=()=>WebAssembly.validate(new Uint8Array([0,97,115,109,1,0,0,0,1,5,1,95,1,120,0]))&&'
    'WebAssembly.validate(new Uint8Array([0,97,115,109,1,0,0,0,1,5,1,96,0,1,123,3,2,1,0,10,10,1,8,0,65,0,253,15,253,98,11]))&&'
    '!WebAssembly.validate(new Uint8Array([0,97,115,109,1,0,0,0,1,4,1,96,0,0,2,23,1,14,119,97,115,109,58,106,115,45,115,116,114,105,110,103,4,99,97,115,116,0,0]),{builtins:["js-string"]})&&'
    'WebAssembly.validate(new Uint8Array([0,97,115,109,1,0,0,0,1,4,1,96,0,0,3,2,1,0,10,13,1,11,0,2,64,31,64,1,2,0,11,11,11]));'
    'var _={blink:!0,gecko:!1,webkit:!1,unknown:!1},'
    'F=()=>navigator.vendor==="Google Inc."||navigator.userAgent.includes("Edg/")?"blink":'
    'navigator.vendor==="Apple Computer, Inc."?"webkit":'
    'navigator.vendor===""&&navigator.userAgent.includes("Firefox")?"gecko":"unknown",'
    'C=F(),K=()=>typeof ImageDecoder>"u"?!1:C==="blink",'
    'B=()=>typeof Intl.v8BreakIterator<"u"&&typeof Intl.Segmenter<"u",'
    'D=()=>typeof window.TextCluster<"u",'
    '$=()=>{let n=navigator.userAgent.match(/firefox\\/(\\d+)/i);return n?parseInt(n[1],10):-1},'
    'O=()=>C==="gecko"&&$()<147?!1:window._flutter?.supportsDart2Wasm??T();'
    'var A=(n,e,s,r)=>{let t=s.hasChromiumBreakIterators&&s.hasImageCodecs;'
    'let i=t&&e.canvasKitVariant!=="full",a=i&&e.preferWebParagraph&&s.hasTextCluster;return a||i||r};'
    'var x=async(n,e,s,r)=>{let t=!s.hasImageCodecs||!s.hasChromiumBreakIterators;'
    't&&e.enableWimp&&console.error("wimp");'
    'let i=t?"skwasm_heavy":e.enableWimp?"wimp":"skwasm";return i};})();'
)

_EVAL_PRELOAD_JS = r"""
const fs = require('node:fs');
const vm = require('node:vm');

const [htmlPath, casesJson] = process.argv.slice(1);
const html = fs.readFileSync(htmlPath, 'utf8');
const match = html.match(/<script>(\(function\(\)\{[\s\S]*?\}\)\(\);)<\/script>/);
if (!match) {
  throw new Error('preload script not found in index.html');
}
const scriptSource = match[1];
const cases = JSON.parse(casesJson);
const out = {};

for (const [name, cfg] of Object.entries(cases)) {
  const links = [];
  const fn = function () {};
  const ctx = {
    navigator: { vendor: cfg.vendor, userAgent: cfg.ua },
    location: { search: cfg.search || '' },
    URLSearchParams,
    Uint8Array,
    WebAssembly: cfg.wasm === false
      ? undefined
      : { validate: (_bytes, opts) => !(opts && opts.builtins) },
    ImageDecoder: cfg.imageDecoder ? fn : undefined,
    Intl: cfg.intl === false
      ? undefined
      : {
          v8BreakIterator: cfg.v8Break ? fn : undefined,
          Segmenter: cfg.segmenter === false ? undefined : fn,
        },
    document: {
      createElement(tag) {
        return { tag, rel: '', href: '', as: '', crossOrigin: '', fetchPriority: '' };
      },
      head: {
        appendChild(el) {
          links.push({
            rel: el.rel,
            href: el.href,
            as: el.as,
            crossOrigin: el.crossOrigin,
            fetchPriority: el.fetchPriority,
          });
        },
      },
    },
  };
  ctx.window = ctx;
  if (cfg.textCluster) {
    ctx.TextCluster = fn;
  }
  vm.runInNewContext(scriptSource, ctx);
  out[name] = links;
}
process.stdout.write(JSON.stringify(out));
"""


class WebPreloadContractTest(unittest.TestCase):
    def _write_bundle(self, tmp: Path, flutter_js: str = _SAMPLE_FLUTTER_JS, extra_bootstrap: str = '') -> None:
        app_root = Path(__file__).resolve().parents[2]
        boot_tpl = (app_root / 'web' / 'flutter_bootstrap.js').read_text(encoding='utf-8')
        boot = (
            boot_tpl.replace('{{flutter_js}}', flutter_js)
            .replace('{{flutter_build_config}}', '_flutter.buildConfig = {"builds":[]};')
            + ('\n' + extra_bootstrap if extra_bootstrap else '')
        )
        (tmp / 'flutter.js').write_text(flutter_js, encoding='utf-8')
        (tmp / 'flutter_bootstrap.js').write_text(boot, encoding='utf-8')
        shutil.copyfile(app_root / 'web' / 'index.html', tmp / 'index.html')

    def test_loader_contract_accepts_current_and_fails_on_drift(self):
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            self._write_bundle(tmp)
            self.assertEqual(verify_flutter_loader_contract(tmp), EXPECTED_WASM_ALLOW_LIST)

            mutations = [
                (
                    'wasmAllowList 啟用 webkit',
                    _SAMPLE_FLUTTER_JS.replace('webkit:!1', 'webkit:!0'),
                    '',
                    'wasmAllowList',
                ),
                (
                    'hasImageCodecs 移除 blink 限制',
                    _SAMPLE_FLUTTER_JS.replace('typeof ImageDecoder>"u"?!1:C==="blink"', 'typeof ImageDecoder<"u"'),
                    '',
                    'hasImageCodecs',
                ),
                (
                    'hasChromiumBreakIterators 條件變更',
                    _SAMPLE_FLUTTER_JS.replace('typeof Intl.Segmenter<"u"', 'typeof Intl.Collator<"u"'),
                    '',
                    'hasChromiumBreakIterators',
                ),
                (
                    'skwasm_heavy 選擇條件變更',
                    _SAMPLE_FLUTTER_JS.replace('!s.hasImageCodecs||!s.hasChromiumBreakIterators', '!s.hasImageCodecs'),
                    '',
                    'skwasm_heavy.wasm',
                ),
                (
                    'canvaskit 選擇條件變更',
                    _SAMPLE_FLUTTER_JS.replace('s.hasChromiumBreakIterators&&s.hasImageCodecs', 's.hasImageCodecs'),
                    '',
                    'chromium/canvaskit.wasm',
                ),
                (
                    'Firefox 版本門檻變更',
                    _SAMPLE_FLUTTER_JS.replace('<147?!1:', '<152?!1:'),
                    '',
                    'Firefox',
                ),
                (
                    'WasmGC 位元組探測變更',
                    _SAMPLE_FLUTTER_JS.replace('1,5,1,95,1,120,0', '1,5,1,95,1,121,0'),
                    '',
                    'WasmGC',
                ),
                (
                    'flutter_bootstrap.js 覆寫 wasmAllowList',
                    _SAMPLE_FLUTTER_JS,
                    'config.wasmAllowList = { webkit: true };',
                    'wasmAllowList',
                ),
            ]
            for label, mutated_js, extra_boot, expected_msg in mutations:
                with self.subTest(mutation=label):
                    self._write_bundle(tmp, flutter_js=mutated_js, extra_bootstrap=extra_boot)
                    with self.assertRaises(RuntimeError) as ctx:
                        verify_flutter_loader_contract(tmp)
                    self.assertIn(expected_msg, str(ctx.exception))

            # 缺少 flutter.js 與 flutter_bootstrap.js 時也必須報錯。
            (tmp / 'flutter.js').unlink()
            (tmp / 'flutter_bootstrap.js').unlink()
            with self.assertRaises(RuntimeError):
                verify_flutter_loader_contract(tmp)

    def test_inject_preloads_selects_exact_renderer_and_preserves_js_fallback(self):
        node_bin = shutil.which('node')
        self.assertIsNotNone(node_bin, '測試預載腳本需要 Node.js')
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            self._write_bundle(tmp)
            inject_preloads(
                tmp,
                {'assets/fonts/web/Inter-400.woff2': 'assets/fonts/web/Inter-400.a21f236f.woff2'},
                '7670f6fa',
                'main.dart.aa423425.wasm',
                'main.dart.c6403703.mjs',
            )
            html = (tmp / 'index.html').read_text(encoding='utf-8')
            self.assertNotIn('__TAP_WEB_PRELOADS__', html)
            self.assertIn('Inter-400.a21f236f.woff2', html)
            # 不額外預載 15 KiB 的 skwasm.js／skwasm_heavy.js。
            self.assertNotIn('skwasm.js', html)
            self.assertNotIn('skwasm_heavy.js', html)

            cases = {
                'chromium_normal': {
                    'vendor': 'Google Inc.',
                    'ua': 'Mozilla/5.0 Chrome/136.0.0.0 Safari/537.36',
                    'imageDecoder': True,
                    'v8Break': True,
                },
                'edge_normal': {
                    'vendor': '',
                    'ua': 'Mozilla/5.0 Chrome/136.0.0.0 Safari/537.36 Edg/136.0.0.0',
                    'imageDecoder': True,
                    'v8Break': True,
                },
                'safari_sim_missing_v8_break': {
                    'vendor': 'Google Inc.',
                    'ua': 'Mozilla/5.0 Chrome/136.0.0.0 Safari/537.36',
                    'imageDecoder': True,
                    'v8Break': False,
                },
                'missing_image_decoder': {
                    'vendor': 'Google Inc.',
                    'ua': 'Mozilla/5.0 Chrome/136.0.0.0 Safari/537.36',
                    'imageDecoder': False,
                    'v8Break': True,
                },
                'missing_segmenter': {
                    'vendor': 'Google Inc.',
                    'ua': 'Mozilla/5.0 Chrome/136.0.0.0 Safari/537.36',
                    'imageDecoder': True,
                    'v8Break': True,
                    'segmenter': False,
                },
                'js_fallback_chromium': {
                    'vendor': 'Google Inc.',
                    'ua': 'Mozilla/5.0 Chrome/110.0.0.0 Safari/537.36',
                    'wasm': False,
                    'imageDecoder': True,
                    'v8Break': True,
                },
                'js_fallback_safari': {
                    'vendor': 'Apple Computer, Inc.',
                    'ua': 'Mozilla/5.0 Version/18.4 Safari/605.1.15',
                    'wasm': False,
                    'imageDecoder': False,
                    'v8Break': False,
                },
                'webkit_with_wasmgc_follows_allowlist': {
                    'vendor': 'Apple Computer, Inc.',
                    'ua': 'Mozilla/5.0 Version/26.0 Safari/605.1.15',
                    'wasm': True,
                    'imageDecoder': False,
                    'v8Break': False,
                },
                'firefox_148_with_wasmgc_follows_allowlist': {
                    'vendor': '',
                    'ua': 'Mozilla/5.0 Gecko/20100101 Firefox/148.0',
                    'wasm': True,
                    'imageDecoder': True,
                    'v8Break': False,
                },
                'browser_text_layout_supported': {
                    'vendor': 'Google Inc.',
                    'ua': 'Mozilla/5.0 Chrome/136.0.0.0 Safari/537.36',
                    'search': '?browserTextLayout=1',
                    'imageDecoder': True,
                    'v8Break': True,
                    'textCluster': True,
                },
                'browser_text_layout_unsupported_keeps_skwasm': {
                    'vendor': 'Google Inc.',
                    'ua': 'Mozilla/5.0 Chrome/136.0.0.0 Safari/537.36',
                    'search': '?browserTextLayout=1',
                    'imageDecoder': True,
                    'v8Break': True,
                    'textCluster': False,
                },
            }
            proc = subprocess.run(
                [node_bin, '-e', _EVAL_PRELOAD_JS, str(tmp / 'index.html'), json.dumps(cases)],
                text=True,
                capture_output=True,
                check=True,
            )
            res = json.loads(proc.stdout)

            def hrefs(key: str) -> list[tuple[str, str]]:
                return [(item['rel'], item['href']) for item in res[key]]

            expected_skwasm = [
                ('modulepreload', 'main.dart.c6403703.mjs'),
                ('preload', 'main.dart.aa423425.wasm'),
                ('preload', 'canvaskit/7670f6fa/skwasm.wasm'),
            ]
            expected_skwasm_heavy = [
                ('modulepreload', 'main.dart.c6403703.mjs'),
                ('preload', 'main.dart.aa423425.wasm'),
                ('preload', 'canvaskit/7670f6fa/skwasm_heavy.wasm'),
            ]
            self.assertEqual(hrefs('chromium_normal'), expected_skwasm)
            self.assertEqual(hrefs('edge_normal'), expected_skwasm)
            self.assertEqual(hrefs('safari_sim_missing_v8_break'), expected_skwasm_heavy)
            self.assertEqual(hrefs('missing_image_decoder'), expected_skwasm_heavy)
            self.assertEqual(hrefs('missing_segmenter'), expected_skwasm_heavy)
            self.assertEqual(
                hrefs('js_fallback_chromium'),
                [
                    ('preload', 'main.dart.js'),
                    ('preload', 'canvaskit/7670f6fa/chromium/canvaskit.wasm'),
                ],
            )
            self.assertEqual(
                hrefs('js_fallback_safari'),
                [
                    ('preload', 'main.dart.js'),
                    ('preload', 'canvaskit/7670f6fa/canvaskit.wasm'),
                ],
            )
            self.assertEqual(
                hrefs('webkit_with_wasmgc_follows_allowlist'),
                [
                    ('preload', 'main.dart.js'),
                    ('preload', 'canvaskit/7670f6fa/canvaskit.wasm'),
                ],
            )
            self.assertEqual(
                hrefs('firefox_148_with_wasmgc_follows_allowlist'),
                [
                    ('preload', 'main.dart.js'),
                    ('preload', 'canvaskit/7670f6fa/canvaskit.wasm'),
                ],
            )
            self.assertEqual(
                hrefs('browser_text_layout_supported'),
                [
                    ('preload', 'main.dart.js'),
                    ('preload', 'canvaskit/7670f6fa/webparagraph/canvaskit.wasm'),
                ],
            )
            self.assertEqual(hrefs('browser_text_layout_unsupported_keeps_skwasm'), expected_skwasm)

            # 若未來 Flutter 在 wasmAllowList 開放 webkit/gecko，缺少 v8BreakIterator 或 ImageDecoder 時自動預載 skwasm_heavy.wasm。
            self._write_bundle(tmp)
            inject_preloads(
                tmp,
                {},
                '7670f6fa',
                'main.dart.aa423425.wasm',
                'main.dart.c6403703.mjs',
                wasm_allow={'blink': True, 'gecko': True, 'webkit': True, 'unknown': False},
            )
            proc2 = subprocess.run(
                [
                    node_bin,
                    '-e',
                    _EVAL_PRELOAD_JS,
                    str(tmp / 'index.html'),
                    json.dumps({
                        'webkit': cases['webkit_with_wasmgc_follows_allowlist'],
                        'firefox': cases['firefox_148_with_wasmgc_follows_allowlist'],
                    }),
                ],
                text=True,
                capture_output=True,
                check=True,
            )
            res2 = json.loads(proc2.stdout)
            self.assertEqual([(i['rel'], i['href']) for i in res2['webkit']], expected_skwasm_heavy)
            self.assertEqual([(i['rel'], i['href']) for i in res2['firefox']], expected_skwasm_heavy)


if __name__ == '__main__':
    unittest.main()
