// Flutter 原生時間軸的建置／繪製樣本以微秒記錄；分別核對各更新率的預算，不把管線兩階段相加當成 FPS。
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

function phase(samples, budget) {
  const times = samples.filter((value) => Number.isFinite(value) && value >= 0).sort((a, b) => a - b);
  const quantile = (p) => times.length ? times[Math.ceil(times.length * p) - 1] / 1000 : null;
  return {
    samples: times.length,
    p95Ms: quantile(0.95),
    p99Ms: quantile(0.99),
    maxMs: times.length ? times.at(-1) / 1000 : null,
    overBudget: times.filter((value) => value > budget).length,
  };
}

export function frameBudgets(summary) {
  if (!Array.isArray(summary.frame_build_times) || !Array.isArray(summary.frame_rasterizer_times)) {
    throw new Error('需要 Flutter 原生时间轴的 frame_build_times 与 frame_rasterizer_times（微秒）');
  }
  return {
    // 超過建置／繪製預算與螢幕實際漏呈現的畫格不同；Web 另用瀏覽器追蹤。
    measurement: 'native_pipeline_durations_not_presented_fps',
    rates: [60, 90, 120].map((hz) => ({
      hz,
      budgetMs: 1000 / hz,
      build: phase(summary.frame_build_times, 1e6 / hz),
      raster: phase(summary.frame_rasterizer_times, 1e6 / hz),
    })),
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.length < 3) throw new Error('用法：node app/tool/frame-budget.mjs <timeline_summary.json> [...]');
  const reports = process.argv.slice(2).map((file) => ({ file, ...frameBudgets(JSON.parse(readFileSync(file, 'utf8'))) }));
  console.log(JSON.stringify(reports, null, 2));
}
