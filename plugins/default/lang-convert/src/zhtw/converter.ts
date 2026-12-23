// 動態載入的進入點：引擎、用語規則與 OpenCC 字典一起打包成同一個獨立的 chunk
// （字典約 1.1 MB），只由 ./load 與對話搜尋的對照表（../folding.ts）以 import() 載入。別的
// 地方不要靜態 import 它，也不要靜態 import ./engine 或 ./opencc/dicts（型別除外），否則會被
// 打包進插件的入口。
export { createEngine, createEngineAsync } from './engine';
export * as dicts from '../../data/opencc/dicts';
