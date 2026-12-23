import assert from 'node:assert/strict';
import { test } from 'node:test';
import { frameBudgets } from './frame-budget.mjs';

test('核對微秒與 120 Hz 預算，兩階段各自計算', () => {
  const { rates } = frameBudgets({
    frame_build_times: [1000, 8333, 8334, 12000, 16667],
    frame_rasterizer_times: [7000, 7000, 7000, 7000, 7000],
  });
  assert.equal(rates[2].hz, 120);
  assert.equal(rates[2].build.overBudget, 3);
  assert.equal(rates[2].raster.overBudget, 0);
  assert.equal(rates[1].build.overBudget, 2);
  assert.equal(rates[0].build.overBudget, 1);
  assert.equal(rates[2].build.p99Ms, 16.667);
});

test('沒有樣本不可視為零耗時；忽略無效時間，不接受 Web RAF 當原生時間軸', () => {
  const result = frameBudgets({ frame_build_times: [], frame_rasterizer_times: [-1, NaN, 1000] });
  assert.equal(result.rates[2].build.p99Ms, null);
  assert.equal(result.rates[2].build.samples, 0);
  assert.equal(result.rates[2].raster.samples, 1);
  assert.throws(() => frameBudgets({ frames: [16.7, 8.3] }), /frame_build_times/);
});
