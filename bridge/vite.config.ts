// 預覽頁的標注腳本（src/tapBridge.ts）：單獨建置成一個不分塊、不載入別的檔的 tap-bridge.js，放在 bridge/dist。
// 開發伺服器預覽、HTML 檔開啟標注時，後端讀它、加進預覽的頁面（/__tap/bridge.js；後端找的位置見 server/src/update.rs
// 的 annotation_script）。發佈包把它放在 bridge/，與 Flutter 用戶端獨立建置。
// 在預覽的主機名稱下，/assets/… 是開發伺服器自己的路徑，所以它不能跟網頁端共用分塊。
// `--mode early` 建的是另一支很小的記錄腳本 tap-bridge-early.js（src/early.ts，/__tap/early.js）：插在標注腳本
// 前面、不 defer，頁面一開始丟的錯也記得到（見 src/watchErrors.ts）。iife 一次只能建一個入口，所以分兩次建。
// 不依賴 React，Flutter 網頁與原生用戶端皆共用同一支標注腳本。
import { defineConfig } from 'vite';

const ENTRIES = {
  bridge: { entry: 'src/tapBridge.ts', name: 'TapBridge', file: 'tap-bridge.js' },
  early: { entry: 'src/early.ts', name: 'TapBridgeEarly', file: 'tap-bridge-early.js' },
};

export default defineConfig(({ mode }) => {
  const target = mode === 'early' ? ENTRIES.early : ENTRIES.bridge;
  return {
    publicDir: false,
    build: {
      outDir: 'dist',
      // 先建的標注腳本清掉上次的輸出，後建的記錄腳本留著它。
      emptyOutDir: mode !== 'early',
      lib: {
        entry: target.entry,
        name: target.name,
        formats: ['iife'],
        fileName: () => target.file,
      },
    },
  };
});
