import { defineConfig } from 'vitest/config';

// Flutter 沿用的標注、插件資料與主題驗證；不再載入已退役的 React 網頁工程。
export default defineConfig({
  test: {
    include: [
      'bridge/src/**/*.test.ts',
      'plugins/default/*/src/**/*.test.ts',
      'scripts/theme-check/*.test.ts',
    ],
    css: { include: [/docs\/extensions\/.+\.css/] },
  },
});
