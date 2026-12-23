#!/usr/bin/env node
// 验收常驻区域的接缝对齐实体像素（app/lib/ui/pixel_seam.dart）：电脑版浅色、深色在 1.25、1.5、2 倍屏幕上打开会话页，
// 读截图的像素，检查会话栏右缘、标签列底边、会话栏底栏上缘这三条接缝：线由整数个实体像素组成，没有颜色介于底色与线色之间、
// 只盖到一部分的像素（那就是发糊的线）。
// 用法：node scripts/preview/pixel-seams.mjs --server <tap-code-server> --app <网页版> --out <目录>
import path from 'node:path';
import { VIEWS, openApp, run, until, waitText } from './kit.mjs';

/// 三条接缝的量法（CSS 像素）：横着量的是竖线，竖着量的是横线。会话栏宽度照默认的 272。
const SEAMS = [
  { name: '会话栏右缘', across: 'x', at: 400, from: 262, to: 282 },
  { name: '标签列底边', across: 'y', at: 800, from: 38, to: 54 },
  { name: '会话栏底栏上缘', across: 'y', at: 130, from: 774, to: 794 },
];

/// 截图在页面里解码，读每一条量线上的灰度（0–255）。
async function samples(page, png, scale) {
  return page.evaluate(
    async ({ data, seams, scale }) => {
      const image = new Image();
      image.src = `data:image/png;base64,${data}`;
      await image.decode();
      const canvas = new OffscreenCanvas(image.width, image.height);
      const context = canvas.getContext('2d');
      context.drawImage(image, 0, 0);
      return seams.map((seam) => {
        const values = [];
        for (let i = Math.round(seam.from * scale); i <= Math.round(seam.to * scale); i++) {
          const [x, y] =
            seam.across === 'x'
              ? [i, Math.round(seam.at * scale)]
              : [Math.round(seam.at * scale), i];
          const [r, g, b] = context.getImageData(x, y, 1, 1).data;
          values.push(Math.round(0.299 * r + 0.587 * g + 0.114 * b));
        }
        return values;
      });
    },
    { data: png.toString('base64'), seams: SEAMS, scale },
  );
}

/// 一条量线：两端是两边的底色，离两边都最远的是线色；介于其间、离三者都超过 1 的像素算发糊。
function judge(values) {
  const a = values[0];
  const b = values[values.length - 1];
  const seam = values.reduce(
    (best, v) =>
      Math.min(Math.abs(v - a), Math.abs(v - b)) > Math.min(Math.abs(best - a), Math.abs(best - b))
        ? v
        : best,
    a,
  );
  const near = (v, c) => Math.abs(v - c) <= 1;
  const line = values.filter((v) => near(v, seam) && !near(v, a) && !near(v, b)).length;
  const blurred = values.filter((v) => !near(v, a) && !near(v, b) && !near(v, seam));
  return { line, blurred };
}

await run(async ({ backend, browser, report, opts }) => {
  const session = await backend.startSession({ agent: 'claude' });
  await backend.api('POST', `/sessions/${session.id}/queue`, { text: '量接缝' });
  await until(
    '假的 Claude Code 回复',
    async () => backend.cliLog().some((item) => item.text.includes('量接缝')),
    20000,
  );
  for (const base of VIEWS.filter((view) => !view.mobile)) {
    for (const scale of [1.25, 1.5, 2]) {
      const view = { ...base, scale, id: `${base.id}-${scale}x` };
      const page = await openApp(browser, backend, view, { hash: `#/s/${session.id}` });
      try {
        await waitText(page, '已处理', { timeout: 20000 });
        await page.waitForTimeout(1200);
        const png = await page.screenshot({ path: path.join(opts.out, `${view.id}.png`) });
        const measured = await samples(page, png, scale);
        SEAMS.forEach((seam, index) => {
          const { line, blurred } = judge(measured[index]);
          report.check(
            view.id,
            `${seam.name}：${line} 个实体像素，没有发糊的像素`,
            line >= 1 && blurred.length === 0,
            measured[index].join(' '),
          );
        });
      } catch (error) {
        report.check(view.id, '流程', false, String(error?.message ?? error).slice(0, 2000));
      } finally {
        await page.context().close();
      }
    }
  }
});
