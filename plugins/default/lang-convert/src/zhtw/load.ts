// 載入繁體轉換引擎（./engine，字典見 ./opencc）。改寫自 codeg fork 的
// src/lib/fork/zh-tw/load.ts：那邊的草稿是 TipTap editor，這裡是 textarea 的字串。
//
// 字典約 1.1 MB，第一次需要時才以動態 import 載入（./converter 是獨立的 chunk），
// 不影響頁面平常的載入；之後重複使用同一個引擎。
import type { ConvertOptions, ZhTwEngine } from './engine';
import { pairSetting, personalSetting, styleSetting } from './settings';
import { taiwanPunctuation } from './taiwan-punctuation';
import { isTaiwanPair, pairKey, variant, type Pair } from './variants';

// 每個轉換方向一個引擎：簡體轉臺灣用語用自己的引擎（./converter），其他方向用 OpenCC
// （./variant-engine）。第一次用到那個方向才載入、建立，之後重複使用。
const engines = new Map<string, Promise<ZhTwEngine>>();
const loaded = new Map<string, ZhTwEngine>();
const listeners = new Set<() => void>();

/** 引擎載入到哪裡了：載入失敗時輸入卡顯示原因、可以重試。 */
export interface ZhTwStatus {
  state: 'idle' | 'loading' | 'ready' | 'failed';
  /** 從開始載入到建好（或失敗）花了多久 */
  ms?: number;
  error?: string;
}
const IDLE: ZhTwStatus = { state: 'idle' };
const statuses = new Map<string, ZhTwStatus>();

function settle(key: string, status: ZhTwStatus) {
  statuses.set(key, status);
  for (const listener of listeners) listener();
}

export function loadZhTw(pair: Pair = pairSetting.get()): Promise<ZhTwEngine> {
  const key = pairKey(pair);
  let engine = engines.get(key);
  if (!engine) {
    const started = performance.now();
    const elapsed = () => Math.round(performance.now() - started);
    statuses.set(key, { state: 'loading' });
    engine = (
      isTaiwanPair(pair)
        ? // 分段建立，打字與捲動不會被一兩百毫秒的建立卡住。
          import('./converter')
            .then(({ createEngineAsync, dicts }) => createEngineAsync(dicts))
            .then(selfTest)
        : import('./variant-engine').then(({ createVariantEngine }) => createVariantEngine(pair))
    )
      .then((built) => {
        loaded.set(key, built);
        settle(key, { state: 'ready', ms: elapsed() });
        return built;
      })
      .catch((error: unknown) => {
        // 載入失敗（例如部署換版後舊 chunk 不在了）不要卡死，下次再試。
        engines.delete(key);
        const message = error instanceof Error ? `${error.name}: ${error.message}` : String(error);
        settle(key, { state: 'failed', ms: elapsed(), error: message.slice(0, 160) });
        throw error;
      });
    engines.set(key, engine);
  }
  return engine;
}

/**
 * 建好先自己試轉一次：轉不動（瀏覽器的字串處理出了問題之類）就當成載入失敗，輸入卡說原因，
 * 不會建好了卻安靜地什麼都不轉。
 */
function selfTest(engine: ZhTwEngine): ZhTwEngine {
  const out = engine.convert('这个问题是什么');
  if (out !== '這個問題是什麼') throw new Error(`转换自检没通过（这个问题是什么 → ${out}）`);
  return engine;
}

/** 目前這個方向的引擎載入狀態（同一個狀態沒變就是同一個物件）。 */
export function zhtwStatus(): ZhTwStatus {
  return statuses.get(pairKey(pairSetting.get())) ?? IDLE;
}

/** 目前這個方向已經載入好的引擎，還沒載入時為 null。傳送前自動轉換靠它同步轉換。 */
export function getLoadedZhTw(): ZhTwEngine | null {
  return loaded.get(pairKey(pairSetting.get())) ?? null;
}

/** 引擎載入完成或失敗、或換了轉換方向時通知（不論是誰觸發的載入）。 */
export function subscribeZhTwLoaded(listener: () => void): () => void {
  listeners.add(listener);
  const off = pairSetting.subscribe(listener);
  return () => {
    listeners.delete(listener);
    off();
  };
}

/** 轉成目標寫法後的標點：繁體（臺灣、香港、標準）換成全形，簡體與日文不動。 */
export function targetPunctuation(pair: Pair = pairSetting.get()): (text: string) => string {
  return variant(pair.to).fullwidth ? taiwanPunctuation : (text) => text;
}

/**
 * 這則草稿轉換時用的選項：目前的寫法與個人詞庫、這則草稿點選過的寫法，以及整則
 * 草稿大致是不是簡體（決定簡繁同形的片段要不要轉）。
 */
export function draftOptions(
  zh: ZhTwEngine,
  draft: string,
  choices: ReadonlyMap<string, string>,
): ConvertOptions {
  return {
    style: styleSetting.get(),
    personal: personalSetting.get(),
    choices,
    assumeSimplified: zh.leansSimplified(draft),
  };
}

/** 轉換草稿的一段文字：字與詞（引擎）之後，標點也換成臺灣的寫法。 */
export function draftConverter(
  zh: ZhTwEngine,
  draft: string,
  choices: ReadonlyMap<string, string>,
): (text: string) => string {
  const options = draftOptions(zh, draft, choices);
  const punctuation = targetPunctuation();
  return (text) => punctuation(zh.convert(text, options));
}
