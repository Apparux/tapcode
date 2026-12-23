#!/usr/bin/env node
// 建置預設插件：plugins/default/<id>/src/main.ts → dist/main.js（esbuild：ES 模組、拆塊、壓縮），
// 保留既有插件格式與共享資料，供內核的插件清單與 Flutter 資源產生工具使用。build.json 可以列出
// 另外要複製的檔案（例如 KaTeX 的樣式與字型）：[[來源（相對倉庫根目錄）, 目的地（相對插件資料夾）]]。
//
// 插件跟頁面共用同一份 React：react、react/jsx-runtime（與 react/jsx-dev-runtime）不打包，換成讀
// globalThis.__TAP_SHARED__ 的小模組，宿主在載入插件前放好（pluginHost.ts）。lucide-react 這類只
// 相依 react 的程式庫照常打包，裡面的 react 也走這裡。
// 用法：node scripts/build-plugins.mjs [插件 id …]
import { build } from 'esbuild';
import { cpSync, existsSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const root = new URL('..', import.meta.url).pathname;
const require = createRequire(join(root, 'package.json'));

/** 共用的模組要匯出的名稱：照這次裝的 React 列出全部（插件用到哪個都有）。 */
const names = (module) =>
  Object.keys(require(module)).filter(
    (name) => name !== 'default' && /^[A-Za-z_$][\w$]*$/.test(name),
  );
const SHARED = {
  react: { from: 'react', names: names('react'), withDefault: true },
  'react/jsx-runtime': { from: 'jsxRuntime', names: names('react/jsx-runtime') },
  // 開發版的 jsxDEV 換成 jsx（前三個參數一樣），宿主只給正式版的 runtime。
  'react/jsx-dev-runtime': {
    from: 'jsxRuntime',
    names: ['Fragment'],
    extra: 'export const jsxDEV = (type, props, key) => shared.jsx(type, props, key);',
  },
};

const sharedReact = {
  name: 'tap-shared-react',
  setup(build) {
    build.onResolve({ filter: /^react(\/jsx-runtime|\/jsx-dev-runtime)?$/ }, (args) => ({
      path: args.path,
      namespace: 'tap-shared',
    }));
    build.onLoad({ filter: /.*/, namespace: 'tap-shared' }, (args) => {
      const { from, names, withDefault, extra } = SHARED[args.path];
      const lines = [
        `const shared = globalThis.__TAP_SHARED__?.${from};`,
        `if (!shared) throw new Error('Tap-Code 的插件宿主没有提供 ${args.path}');`,
        ...(withDefault ? ['export default shared.default ?? shared;'] : []),
        `export const { ${names.join(', ')} } = shared;`,
        ...(extra ? [extra] : []),
      ];
      return { contents: lines.join('\n'), loader: 'js' };
    });
  },
};
const folder = join(root, 'plugins/default');
const wanted = process.argv.slice(2);
const ids = readdirSync(folder, { withFileTypes: true })
  .filter((entry) => entry.isDirectory() && !entry.name.startsWith('.'))
  .map((entry) => entry.name)
  .filter((id) => !wanted.length || wanted.includes(id))
  .filter((id) => existsSync(join(folder, id, 'src/main.ts')));

let failed = false;
for (const id of ids) {
  const dir = join(folder, id);
  const dist = join(dir, 'dist');
  rmSync(dist, { recursive: true, force: true });
  try {
    await build({
      entryPoints: [join(dir, 'src/main.ts')],
      outdir: dist,
      bundle: true,
      format: 'esm',
      splitting: true,
      minify: true,
      target: 'es2022',
      platform: 'browser',
      chunkNames: 'chunks/[name]-[hash]',
      // 第三方程式庫的授權說明寫進 dist/main.js.LEGAL.txt 之類的檔案，不塞在程式裡。
      legalComments: 'external',
      logLevel: 'warning',
      define: { 'process.env.NODE_ENV': '"production"' },
      // 中文照原樣輸出（不轉成 \uXXXX，字典不會大一倍）；ES 模組一律當成 UTF-8 解讀。
      charset: 'utf8',
      // .tsx 的 JSX 照 React 17 起的寫法（react/jsx-runtime），由上面換成頁面的那一份。
      jsx: 'automatic',
      plugins: [sharedReact],
    });
    const extra = join(dir, 'build.json');
    if (existsSync(extra))
      for (const [from, to] of JSON.parse(readFileSync(extra, 'utf8')).copy ?? [])
        cpSync(join(root, from), join(dir, to), { recursive: true });
    console.log(`✓ ${id}`);
  } catch (error) {
    failed = true;
    console.error(`✗ ${id}：${error.message}`);
  }
}
process.exit(failed ? 1 : 0);
