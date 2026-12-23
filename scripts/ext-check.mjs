#!/usr/bin/env node
// 檢查擴充的資料夾合不合規範（docs/extensions/）：node scripts/ext-check.mjs <資料夾>…
// 主題用的是前端套用時同一份驗證（scripts/theme-check/themeCheck.ts，Node 直接載入 TypeScript）。
// 有錯誤（error）時退出碼是 1；警告（warning）照列但不算失敗。
import { readFileSync, readdirSync, existsSync, lstatSync } from 'node:fs';
import { basename, join, resolve } from 'node:path';
import { checkTheme } from './theme-check/themeCheck.ts';

const root = new URL('..', import.meta.url).pathname;
const { tokens, harnesses } = JSON.parse(
  readFileSync(join(root, 'docs/extensions/tokens.json'), 'utf8'),
);

/** 資料夾裡的檔案（相對路徑；只看第一層與 fonts/、assets/，跟伺服器一樣）。 */
function filesOf(dir) {
  const files = [];
  for (const name of readdirSync(dir)) {
    const path = join(dir, name);
    const stat = lstatSync(path);
    if (stat.isDirectory() && (name === 'fonts' || name === 'assets'))
      for (const inner of readdirSync(path)) files.push(`${name}/${inner}`);
    else if (stat.isFile()) files.push(name);
  }
  return files;
}

let failed = false;
const targets = process.argv.slice(2);
if (!targets.length) {
  console.log('用法：node scripts/ext-check.mjs <主题或插件的文件夹>…');
  process.exit(2);
}
for (const target of targets) {
  const dir = resolve(target);
  const id = basename(dir);
  console.log(`\n${target}`);
  if (existsSync(join(dir, 'theme.json'))) {
    let manifest;
    try {
      manifest = JSON.parse(readFileSync(join(dir, 'theme.json'), 'utf8'));
    } catch (error) {
      console.log(`  error  T-02  theme.json 读不懂：${error.message}`);
      failed = true;
      continue;
    }
    const css =
      typeof manifest.css === 'string' && existsSync(join(dir, manifest.css))
        ? readFileSync(join(dir, manifest.css), 'utf8')
        : null;
    const output = checkTheme({ id, manifest, css, files: filesOf(dir), tokens, harnesses });
    for (const problem of output.problems)
      console.log(`  ${problem.level.padEnd(7)}${problem.rule.padEnd(6)}${problem.message}`);
    const errors = output.problems.filter((problem) => problem.level === 'error').length;
    const warnings = output.problems.length - errors;
    console.log(
      errors ? `  ✗ ${errors} 个错误、${warnings} 个警告` : `  ✓ 通过（${warnings} 个警告）`,
    );
    if (errors) failed = true;
  } else if (existsSync(join(dir, 'plugin.json'))) {
    console.log('  插件的检查在第 2 阶段加上（docs/extensions/plugins.md）');
  } else {
    console.log('  不是主题也不是插件：找不到 theme.json 或 plugin.json');
    failed = true;
  }
}
process.exit(failed ? 1 : 0);
