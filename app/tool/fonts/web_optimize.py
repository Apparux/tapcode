#!/usr/bin/env python3
"""Flutter 網頁版建置後優化：
1. 將 20 個 KaTeX 公式字型自首屏 FontManifest.json 抽離至 math_fonts.json，待渲染數學公式時按需載入。
2. 為網頁固定字型（assets/fonts/web/*.woff2）、canvaskit/ 與 Wasm 主模組／延遲分塊加入 8 碼內容雜湊，支援 immutable 長期快取。
3. 在 index.html 依瀏覽器 WasmGC 能力精準預載主程式與引擎（fetchpriority="high"），避免大中文字型搶佔首屏核心頻寬。
4. 移除瀏覽器不使用的除錯符號檔（*.symbols），並對大檔預壓縮 Brotli-11 (.br) 與 Gzip-9 (.gz)。
"""
import gzip
import hashlib
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

try:
    import brotli as _py_brotli
except ImportError:
    _py_brotli = None

COMPRESS_EXTS = {'.js', '.mjs', '.wasm', '.ttf', '.otf', '.json', '.bin', '.svg', '.css', '.html'}
MIN_COMPRESS_BYTES = 1024
WASM_MODULE_RE = re.compile(r'^main\.dart_module\d+\.wasm$')


def sha8(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()[:8]


def split_math_fonts(web_dir: Path) -> int:
    """把 KaTeX 公式字型從首屏 FontManifest.json 移出，另外寫入 assets/math_fonts.json。"""
    manifest_path = web_dir / 'assets' / 'FontManifest.json'
    if not manifest_path.is_file():
        return 0
    manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
    kept = []
    math_fonts = []
    for entry in manifest:
        family = entry.get('family', '')
        if family.startswith('packages/flutter_math_fork/KaTeX_'):
            math_fonts.append(entry)
        else:
            kept.append(entry)
    manifest_path.write_text(json.dumps(kept, separators=(',', ':')), encoding='utf-8')
    (web_dir / 'assets' / 'math_fonts.json').write_text(
        json.dumps(math_fonts, separators=(',', ':')),
        encoding='utf-8',
    )
    return sum(len(entry.get('fonts', [])) for entry in math_fonts)


def fingerprint_web_fonts(web_dir: Path) -> dict[str, str]:
    """為 FontManifest.json 裡的網頁固定 WOFF2 字型加上 8 碼內容雜湊，供瀏覽器永久快取；回傳原路徑對映表。"""
    manifest_path = web_dir / 'assets' / 'FontManifest.json'
    if not manifest_path.is_file():
        return {}
    manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
    renamed: dict[str, str] = {}
    for entry in manifest:
        for item in entry.get('fonts', []):
            asset = item.get('asset', '')
            if not asset.startswith('assets/fonts/web/') or not asset.endswith('.woff2'):
                continue
            if asset in renamed:
                item['asset'] = renamed[asset]
                continue
            src = web_dir / 'assets' / asset
            if not src.is_file():
                continue
            digest = sha8(src.read_bytes())
            new_name = f'{src.stem}.{digest}{src.suffix}'
            dst = src.with_name(new_name)
            src.rename(dst)
            new_asset = f'{Path(asset).parent.as_posix()}/{new_name}'
            renamed[asset] = new_asset
            item['asset'] = new_asset
    manifest_path.write_text(json.dumps(manifest, separators=(',', ':')), encoding='utf-8')
    return renamed


def fingerprint_wasm_bundles(web_dir: Path) -> tuple[str, str, dict[str, str]]:
    """為 main.dart.wasm、main.dart.mjs 與全部 main.dart_module*.wasm 延遲分塊加上 8 碼內容雜湊，並更新 flutter_bootstrap.js。"""
    main_wasm = 'main.dart.wasm'
    main_mjs = 'main.dart.mjs'
    module_map: dict[str, str] = {}

    wasm_src = web_dir / 'main.dart.wasm'
    if wasm_src.is_file():
        digest = sha8(wasm_src.read_bytes())
        main_wasm = f'main.dart.{digest}.wasm'
        wasm_src.rename(web_dir / main_wasm)

    mjs_src = web_dir / 'main.dart.mjs'
    if mjs_src.is_file():
        digest = sha8(mjs_src.read_bytes())
        main_mjs = f'main.dart.{digest}.mjs'
        mjs_src.rename(web_dir / main_mjs)

    for src in sorted(web_dir.iterdir()):
        if not src.is_file() or not WASM_MODULE_RE.match(src.name):
            continue
        digest = sha8(src.read_bytes())
        new_name = f'{src.stem}.{digest}{src.suffix}'
        src.rename(web_dir / new_name)
        module_map[src.name] = new_name

    bootstrap = web_dir / 'flutter_bootstrap.js'
    if bootstrap.is_file():
        text = bootstrap.read_text(encoding='utf-8')
        text = text.replace('"mainWasmPath":"main.dart.wasm"', f'"mainWasmPath":"{main_wasm}"')
        text = text.replace('"jsSupportRuntimePath":"main.dart.mjs"', f'"jsSupportRuntimePath":"{main_mjs}"')
        text = text.replace('__TAP_WASM_MODULE_MAP__', json.dumps(module_map, separators=(',', ':')))
        bootstrap.write_text(text, encoding='utf-8')

    return main_wasm, main_mjs, module_map


def fingerprint_canvaskit(web_dir: Path) -> str:
    """移除未用於瀏覽器的 .symbols 除錯檔，並將 canvaskit/ 移至帶 8 碼內容雜湊的子目錄。"""
    ck_dir = web_dir / 'canvaskit'
    if not ck_dir.is_dir():
        return ''
    for sym in list(ck_dir.rglob('*.symbols')):
        sym.unlink()
    hasher = hashlib.sha256()
    for path in sorted(p for p in ck_dir.rglob('*') if p.is_file()):
        hasher.update(path.relative_to(ck_dir).as_posix().encode('utf-8'))
        hasher.update(path.read_bytes())
    digest = hasher.hexdigest()[:8]
    staged = web_dir / f'.canvaskit-{digest}'
    if staged.exists():
        shutil.rmtree(staged)
    ck_dir.rename(staged)
    ck_dir.mkdir(parents=True, exist_ok=True)
    staged.rename(ck_dir / digest)
    bootstrap = web_dir / 'flutter_bootstrap.js'
    if bootstrap.is_file():
        text = bootstrap.read_text(encoding='utf-8')
        text = text.replace('__TAP_CANVASKIT_BASE_URL__', f'canvaskit/{digest}/')
        bootstrap.write_text(text, encoding='utf-8')
    return digest


def inject_preloads(
    web_dir: Path,
    renamed_fonts: dict[str, str],
    ck_hash: str,
    main_wasm: str,
    main_mjs: str,
) -> None:
    """在 index.html 注入首屏關鍵資源預載：先以高優先級預載主程式與引擎，再預載輕量 Inter-400，避免大中文字型競爭首屏頻寬。"""
    index_path = web_dir / 'index.html'
    if not index_path.is_file():
        return
    html = index_path.read_text(encoding='utf-8')
    marker = '<!-- __TAP_WEB_PRELOADS__ -->'
    if marker not in html:
        return
    ck_prefix = f'canvaskit/{ck_hash}/' if ck_hash else 'canvaskit/'
    lines = [
        # 探測條件對齊 Flutter 3.50 flutter_bootstrap.js，只在確定採用的路徑上高優先級預載主程式與渲染引擎。
        '    <script>'
        '(function(){'
        'var p=function(h,a,r,pr){var l=document.createElement("link");l.rel=r||"preload";l.href=h;'
        'if(a)l.as=a;if(a==="fetch"||r==="modulepreload")l.crossOrigin="anonymous";'
        'if(pr)l.fetchPriority=pr;document.head.appendChild(l);};'
        'var ua=navigator.userAgent,ff=ua.match(/firefox\\/(\\d+)/i);'
        'var wasm=!(navigator.vendor===""&&ff&&parseInt(ff[1],10)<147)&&typeof WebAssembly==="object"&&'
        'WebAssembly.validate(new Uint8Array([0,97,115,109,1,0,0,0,1,5,1,95,1,120,0]))&&'
        'WebAssembly.validate(new Uint8Array([0,97,115,109,1,0,0,0,1,5,1,96,0,1,123,3,2,1,0,10,10,1,8,0,65,0,253,15,253,98,11]))&&'
        '!WebAssembly.validate(new Uint8Array([0,97,115,109,1,0,0,0,1,4,1,96,0,0,2,23,1,14,119,97,115,109,58,106,115,45,115,116,114,105,110,103,4,99,97,115,116,0,0]),{builtins:["js-string"]})&&'
        'WebAssembly.validate(new Uint8Array([0,97,115,109,1,0,0,0,1,4,1,96,0,0,3,2,1,0,10,13,1,11,0,2,64,31,64,1,2,0,11,11,11]));'
        'var btl=new URLSearchParams(location.search).get("browserTextLayout")==="1";'
        'if(wasm&&!btl){'
        f'p("{main_mjs}","","modulepreload","high");'
        f'p("{main_wasm}","fetch","","high");'
        f'p("{ck_prefix}skwasm.wasm","fetch","","high");'
        '}else{'
        'p("main.dart.js","script","","high");'
        'var blink=navigator.vendor==="Google Inc."||ua.indexOf("Edg/")!==-1;'
        f'if(!btl)p("{ck_prefix}"+(blink?"chromium/canvaskit.wasm":"canvaskit.wasm"),"fetch","","high");'
        '}'
        '})();'
        '</script>'
    ]
    # 只預載輕量的 Inter-400（~63 KB）；較大的 NotoSansSC-400（~409 KB）交由引擎依 FontManifest 並行載入，避免弱網搶佔主程式頻寬。
    inter = renamed_fonts.get('assets/fonts/web/Inter-400.woff2')
    if inter:
        lines.append(f'    <link rel="preload" href="assets/{inter}" as="fetch" crossorigin="anonymous" />')
    index_path.write_text(html.replace(f'    {marker}', '\n'.join(lines)), encoding='utf-8')


_NODE_BROTLI_SCRIPT = r"""
const fs = require('node:fs');
const zlib = require('node:zlib');
const files = JSON.parse(fs.readFileSync(0, 'utf8'));
const opts = { params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 11 } };
let count = 0;
for (const file of files) {
  const raw = fs.readFileSync(file);
  const br = zlib.brotliCompressSync(raw, opts);
  if (br.length < raw.length) {
    fs.writeFileSync(file + '.br', br);
    count++;
  }
}
process.stdout.write(String(count));
"""


def _compress_brotli_batch(targets: list[Path]) -> int:
    """優先使用 Python brotli，缺少時自動回退至 brotli CLI 或 Node.js 內建 zlib（GitHub runner 必帶 Node 24）。"""
    if not targets:
        return 0
    if _py_brotli is not None:
        count = 0
        for path in targets:
            raw = path.read_bytes()
            br_data = _py_brotli.compress(raw, quality=11)
            if len(br_data) < len(raw):
                path.with_name(path.name + '.br').write_bytes(br_data)
                count += 1
        return count
    brotli_bin = shutil.which('brotli')
    if brotli_bin:
        count = 0
        for path in targets:
            dst = path.with_name(path.name + '.br')
            subprocess.run([brotli_bin, '-q', '11', '-f', '-o', str(dst), str(path)], check=True)
            if dst.stat().st_size < path.stat().st_size:
                count += 1
            else:
                dst.unlink(missing_ok=True)
        return count
    node_bin = shutil.which('node')
    if node_bin:
        result = subprocess.run(
            [node_bin, '-e', _NODE_BROTLI_SCRIPT],
            input=json.dumps([str(p) for p in targets]),
            text=True,
            capture_output=True,
            check=True,
        )
        return int(result.stdout.strip() or '0')
    raise RuntimeError('找不到可用的 Brotli 壓縮器（需要 Python brotli、brotli CLI 或 Node.js）')


def precompress(web_dir: Path) -> tuple[int, int]:
    """對大於 1 KB 的可壓縮靜態檔同時預壓出 Brotli-11 (.br) 與 Gzip-9 (.gz)。"""
    gz_count = 0
    targets: list[Path] = []
    for path in sorted(p for p in web_dir.rglob('*') if p.is_file()):
        if path.suffix.lower() not in COMPRESS_EXTS:
            continue
        raw = path.read_bytes()
        if len(raw) <= MIN_COMPRESS_BYTES:
            continue
        targets.append(path)
        gz_data = gzip.compress(raw, compresslevel=9, mtime=0)
        if len(gz_data) < len(raw):
            path.with_name(path.name + '.gz').write_bytes(gz_data)
            gz_count += 1
    br_count = _compress_brotli_batch(targets)
    return br_count, gz_count


def optimize(web_dir: Path) -> None:
    math_count = split_math_fonts(web_dir)
    renamed_fonts = fingerprint_web_fonts(web_dir)
    main_wasm, main_mjs, wasm_modules = fingerprint_wasm_bundles(web_dir)
    ck_hash = fingerprint_canvaskit(web_dir)
    inject_preloads(web_dir, renamed_fonts, ck_hash, main_wasm, main_mjs)
    br_count, gz_count = precompress(web_dir)
    print(
        f'Optimized web bundle: deferred {math_count} KaTeX fonts, '
        f'fingerprinted {len(renamed_fonts)} web fonts, {main_wasm}, {len(wasm_modules)} wasm modules & canvaskit/{ck_hash}/, '
        f'precompressed {br_count} .br & {gz_count} .gz files.',
        flush=True,
    )


if __name__ == '__main__':
    optimize(Path(sys.argv[1]).resolve())
