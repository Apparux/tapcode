// 預覽頁一開始就記報錯的記錄腳本（建置成單獨一個很小的 tap-bridge-early.js，見 bridge/vite.config.ts）：後端把它插在
// <head> 的最前面、標注腳本的前面，不 defer（server devproxy.rs 的 inject_script），頁面在 <head> 裡同步執行的腳本丟的錯
// 也記得到；defer 的標注腳本載入後接手（watchErrors.ts 的 adoptErrors）。用外部檔、不用 inline：頁面的 CSP 常常只允許
// 同源的腳本（`script-src 'self'`），inline 的會被擋下。檔案很小，擋住頁面解析的只有載入它的那一下。只在 Tap-Code 的
// 預覽裡（iframe）記，在新分頁裡直接打開時什麼都不做。
import { startEarly } from './watchErrors';

startEarly();
